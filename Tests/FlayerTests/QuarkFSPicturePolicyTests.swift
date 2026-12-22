import Foundation
import Testing
import os
@testable import Flayer

struct QuarkFSPicturePolicyTests {
    private static func request(_ driveID: String = "quarkfs", title: DriveLookupQuery? = nil) -> DrivePictureRequest {
        let url = URL(string: "https://drive.invalid/sample.mkv")!
        var source = MediaSource(url: url, kind: .url)
        source.driveID = driveID
        var entry = NetworkShareEntry(url: url, name: "sample.mkv", kind: .media, size: 4096, modified: nil)
        entry.etag = "\"sample-v1\""
        entry.helperFrameScope = .verified(DriveBrowserHash.sha256Hex("fixture-generation"))
        return DrivePictureRequest(identity: .init(entry: entry, stable: source, source: .remote(driveID: driveID)),
                                   source: source, title: title)
    }

    private static func result(_ service: LiveDrivePictureService, for request: DrivePictureRequest) async -> DrivePictureState? {
        var last: DrivePictureState?
        for await state in service.pictureStates(for: request) { last = state }
        return last
    }

    @Test(.timeLimit(.minutes(1)))
    func missingQuarkFSPictureDoesNotOpenVideoOrCountAFailureButOtherDrivesStillRead() async throws {
        let root = try ArtworkTestSupport.scratchFolder("picture-policy")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DriveFrameCache(directory: root)
        let reads = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: cache, drives: RemoteDriveRegistry(), tools: .init(ffprobe: nil, ffmpeg: nil),
            meteredMonitor: StaticDriveMeteredPathMonitor(), remoteReader: { source, _, _ in
                reads.withLock { $0.append(source.driveID) }
                return .init(outcome: .none(reason: "fixture", candidates: []), failure: .noData, bytesRead: 0)
            })
        defer { service.endSession(); cache.flush() }
        let quark = Self.request()
        #expect(await Self.result(service, for: quark) == .generated(.notRead))
        #expect(reads.withLock { $0.isEmpty })
        #expect(service.status.driveReadsTotal == 0 && service.status.readFailures.isEmpty)
        #expect(service.cachedState(for: quark.identity) == nil)
        #expect(cache.failure(for: quark.identity) == nil)

        #expect(await Self.result(service, for: Self.request("webdav-fixture")) == .noData)
        #expect(reads.withLock { $0 } == ["webdav-fixture"])
        #expect(service.status.driveReadsTotal == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func matchedQuarkFSFilmStillUsesOnlineArtworkWithoutOpeningVideo() async throws {
        let root = try ArtworkTestSupport.scratchFolder("picture-policy-lookup")
        defer { try? FileManager.default.removeItem(at: root) }
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Glass Harbor (2023)", isFolder: true), kind: .film))
        let ref = DriveArtworkRef(provider: "tmdb", id: "backdrop:/fixture.jpg")
        let match = DriveLookupMatch(titleKey: "glass harbor", provider: "tmdb", providerID: "2", title: "Glass Harbor",
                                    year: 2023, backdrop: ref, hasEpisodeStills: false)
        let lookup = FakeDriveOnlineLookup(outcomes: [query: .matched(match)])
        let cache = DriveFrameCache(directory: root)
        let service = LiveDrivePictureService(
            lookup: lookup, frameCache: cache, drives: RemoteDriveRegistry(), tools: .init(ffprobe: nil, ffmpeg: nil),
            meteredMonitor: StaticDriveMeteredPathMonitor(), remoteReader: { _, _, _ in
                Issue.record("Online artwork must not open the video")
                return .init(outcome: .none(reason: "fixture", candidates: []), failure: .noData, bytesRead: 0)
            })
        defer { service.endSession(); cache.flush() }
        let state = await Self.result(service, for: Self.request(title: query))
        guard case .picture(let picture) = state else { Issue.record("Expected a backdrop"); return }
        #expect(picture.kind == .onlineBackdrop && !picture.imageData.isEmpty)
        #expect(lookup.fetchedImages == [ref])
        #expect(service.status.driveReadsTotal == 0)
    }

    /// Seed one complete block directly, then exercise the real generation and coverage lookup.
    /// Only the final decoder is a stub; neither a listener nor any upstream request is needed.
    @Test(.timeLimit(.minutes(1)))
    func coveredQuarkFSBytesReachCacheSamplerAndDecodeMissNeverFallsThroughToRawVideo() async throws {
        let root = try ArtworkTestSupport.scratchFolder("picture-policy-bytes")
        defer { try? FileManager.default.removeItem(at: root) }
        let req = Self.request()
        let resolver = FixtureResolver(url: req.source.url)
        let version = try #require(resolver.cachedVersion(of: req.source))
        let identity = try #require(RemoteCacheRouting.driveIdentity(driveID: "quarkfs", stable: req.source.url, version: version))
        let bytes = root.appendingPathComponent("bytes")
        let writer = RemoteByteStore(root: bytes, blockSize: 4096, minimumFreeSpace: 0, freeSpace: { _ in 1 << 20 })
        try #require(await writer.write(Data(repeating: 0x42, count: 4096), at: 0, for: identity))
        let remoteCache = RemoteMediaCache(root: bytes, blockSize: 4096, minimumFreeSpace: 0, freeSpace: { _ in 1 << 20 })
        let frameCache = DriveFrameCache(directory: root.appendingPathComponent("frames"))
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let frame = try #require(RGBFrame(width: 2, height: 2, pixels: [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]))
        let choice = PosterFrameChoice(frame: frame, position: 1, score: PosterFrameScorer.score(frame), handling: .sdr, candidates: [])
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache, remoteCache: remoteCache, drives: resolver, tools: .init(ffprobe: nil, ffmpeg: nil),
            meteredMonitor: StaticDriveMeteredPathMonitor(), remoteReader: { _, _, _ in
                Issue.record("A cache-only decode miss must not open the video")
                return .init(outcome: .none(reason: "fixture", candidates: []), failure: .noData, bytesRead: 0)
            }, cachedBytesSampler: { candidate, _, _, _, _, _ in
                #expect(candidate == identity)
                let attempt = attempts.withLock { $0 += 1; return $0 }
                return attempt == 1 ? .none(reason: "fixture cache miss", candidates: []) : .chosen(choice)
            })
        defer { service.endSession(); frameCache.flush() }
        #expect(await Self.result(service, for: req) == .generated(.notRead))
        let state = await Self.result(service, for: req)
        guard case .picture(let picture) = state else { Issue.record("Expected a cached frame on revisit"); return }
        #expect(picture.kind == .cachedBytesFrame && !picture.imageData.isEmpty)
        #expect(attempts.withLock { $0 } == 2)
        #expect(service.status.driveReadsTotal == 0 && service.status.bytesRead == 0)
    }

    private struct FixtureResolver: RemoteDriveResolving {
        let url: URL
        func owns(_ candidate: URL) -> Bool { candidate == url }
        func driveID(of candidate: URL) -> String? { owns(candidate) ? "quarkfs" : nil }
        func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? {
            guard owns(source.url) else { return nil }
            var version = RemoteDriveVersion(size: 4096, etag: "\"sample-v1\"")
            version.helperGeneration = .init(id: "fixture-generation", current: { "fixture-generation" })
            return version
        }
        func resolve(_ source: MediaSource) async throws -> MediaSource { throw URLError(.unsupportedURL) }
        func resolveIfReady(_ source: MediaSource) async -> MediaSource? { nil }
    }
}
