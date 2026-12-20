import AVFoundation
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import Flayer

/// Never bind an offline store in a test to the system Trash, including startup reconciliation.
/// A test exercising a successful Trash operation supplies a second, local-only override.
struct OfflineDiskIsolation: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        let io = OfflineEpisodeDisk.IO(trash: { _ in throw CocoaError(.fileWriteNoPermission) },
                                       volumeFree: { 2_147_483_648 })
        try await OfflineEpisodeDisk.$injectedIO.withValue(io) { try await function() }
    }
}

@Suite("Offline episodes: complete authorized assets", .serialized, .timeLimit(.minutes(2)), OfflineDiskIsolation())
struct OfflineEpisodeTests {
    // One second, four PTS, 32x24 blue H.264, generated only for this suite; no user media.
    private static let movie = Data(base64Encoded: "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAOLbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAo10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAACAAAAAYAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAgAAABAAAAAAIFbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABsG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAXBzdGJsAAAAwHN0c2QAAAAAAAAAAQAAALBhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAACAAGABIAAAASAAAAAAAAAABFExhdmM2My4xLjEwMiBsaWJ4MjY0AAAAAAAAAAAAAAAAGP//AAAANmF2Y0MBZAAK/+EAGWdkAAqs2Ul+XARAAAADAEAAAAMCA8SJZYABAAZo6+PLIsD9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAF6gAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAQAABAAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAAAoY3R0cwAAAAAAAAADAAAAAQAAIAAAAAABAABAAAAAAAIAABAAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAEAAAAAQAAACRzdHN6AAAAAAAAAAAAAAAEAAAC0AAAAA0AAAAMAAAADAAAABRzdGNvAAAAAAAAAAEAAAO7AAAAinVkdGEAAACCbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAABVaWxzdAAAACmpbmFtAAAAIWRhdGEAAAABAAAAAG9mZmxpbmUtc3ludGhldGljAAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYzLjEuMTAyAAAACGZyZWUAAAL9bWRhdAAAAq0GBf//qdxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjUgcjMyMjIgYjM1NjA1YSAtIEguMjY0L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjUgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0xIHJlZj0zIGRlYmxvY2s9MTowOjAgYW5hbHlzZT0weDM6MHgxMTMgbWU9aGV4IHN1Ym1lPTcgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0xNiBjaHJvbWFfbWU9MSB0cmVsbGlzPTEgOHg4ZGN0PTEgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTIgdGhyZWFkcz0xIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTEgYl9iaWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0xIG9wZW5fZ29wPTAgd2VpZ2h0cD0yIGtleWludD0yNTAga2V5aW50X21pbj00IHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAgcmM9Y3JmIG1idHJlZT0xIGNyZj0yMy4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAAG2WIhAAS//7oyfzLLXnmdRqJlloPlacbsHAv4QAAAAlBmiNsQQ/+q4AAAAAIQZ5BeII/L6EAAAAIAZ5iakEPNSA=")!
    private static let tag = "\"episode-v1\""
    private static let hash = SHA256.hash(data: movie).map { String(format: "%02x", $0) }.joined()
    private static let srt = Data("1\n00:00:00,000 --> 00:00:00,900\nFixture only\n".utf8)
    private struct NoDrives: RemoteDriveResolving {
        func owns(_ url: URL) -> Bool { false }
        func driveID(of url: URL) -> String? { nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    }
    private static func parent() throws -> URL {
        let p = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-offline-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: p, withIntermediateDirectories: false); return p
    }
    private static func server() throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "video/mp4", "ETag": tag], body: movie) }
    }
    private static func source(_ p: URL, id: UUID = UUID(), version: OfflineFileVersion? = nil) throws -> OfflinePersonalFileSource {
        let v = try version ?? .init(bytes: movie.count, strongETag: tag, sha256: hash)
        return try .init(id: id, savedDirectory: p, permission: .clearPersonalFileExport, version: { _ in v })
    }
    private static func row(_ n: Int, _ root: URL) -> OfflineEpisodeRef {
        .init(mediaID: Int64(n), url: root.appendingPathComponent("s01e" + String(n) + ".mp4"))
    }
    private static func identity(_ n: Int, _ source: OfflinePersonalFileSource) throws -> OfflineEpisodeIdentity {
        try OfflineEpisodeService.identity(row(n, source.root), source: source)
    }
    private static func captureError(_ f: () async throws -> Void) async -> OfflineEpisodeError? {
        do { try await f(); return nil } catch { return error as? OfflineEpisodeError }
    }

    @Test func defaultOffNoReadAndGrantCannotBeForgedFromPlaybackLink() async throws {
        let parent = try Self.parent(); defer { try? FileManager.default.removeItem(at: parent) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("my-library")
        let source = try Self.source(base), store = try OfflineEpisodeService(cacheParent: parent)
        #expect(try await store.policy(for: "series", source: source) == .init())
        let error = await Self.captureError { _ = try await store.retainNext(titleKey: "series", after: 1,
            ordered: [Self.row(1, base), Self.row(2, base)], source: source) }
        #expect(error == .disabled && server.requests.isEmpty)
        #expect(throws: OfflineEpisodeError.permissionRequired) {
            _ = try OfflinePersonalFileSource(id: UUID(), savedDirectory: base, permission: .playbackOnly,
                                               version: { _ in throw OfflineEpisodeError.unsupported })
        }
        #expect(throws: OfflineEpisodeError.identityUnavailable) { _ = try OfflineFileVersion(bytes: 12, strongETag: "W/\"weak\"") }
        #expect(throws: OfflineEpisodeError.identityUnavailable) { _ = try OfflineFileVersion(bytes: 12) }
        try await store.setPolicy(.init(nextCount: 4), for: "series", source: source)
        let bad: [URL] = [base.appendingPathComponent("playlist.m3u8"), URL(string: base.absoluteString + "/file.mp4?token=dummy")!,
                          server.baseURL.appendingPathComponent("not-library/other.mp4"), base.appendingPathComponent("dash.mpd")]
        let rows = [Self.row(1, base)] + bad.enumerated().map { OfflineEpisodeRef(mediaID: Int64($0.offset + 2), url: $0.element) }
        let result = try await store.retainNext(titleKey: "series", after: 1, ordered: rows + [Self.row(8, base)], source: source)
        #expect(result == (2...5).map { .skipped(Int64($0), .unsupported) })
        #expect(server.requests.isEmpty)
        let amb = await Self.captureError { _ = try await store.retainNext(titleKey: "series", after: 1, ordered: rows + [.init(mediaID: 1, url: bad[0])], source: source) }
        #expect(amb == .ambiguousIdentity)
    }

    @Test func titleQueueToOfflinePlaybackAndReopenWithoutNetwork() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("files")
        let source = try Self.source(base), subtitle = p.appendingPathComponent("picked.srt")
        try Self.srt.write(to: subtitle)
        let files = [9, 2, 3, 1].map { n in TitleDetailFile(id: Int64(n), url: Self.row(n, base).url, title: "Fixture " + String(n), season: 1, episode: n) }
        let title = TitleDetailLocal(titleKey: "testSeries", displayTitle: "Fixture", kind: .series, files: files)
        let queue = try OfflineEpisodeQueue.rows(in: title, playing: Self.row(1, base).url, drives: NoDrives())
        #expect(queue.map(\.mediaID) == [1, 2, 3, 9])
        let two = try Self.identity(2, source), three = try Self.identity(3, source)
        do {
            let first = try OfflineEpisodeService(cacheParent: p)
            try await first.setPolicy(.init(nextCount: 2, includeSelectedCaptions: true), for: title.titleKey, source: source)
            let result = try await first.retainNext(in: title, playing: Self.row(1, base).url, source: source,
                                                    selectedLocalCaptions: [2: subtitle], drives: NoDrives())
            #expect(result == [.ready(two), .ready(three)])
            #expect(server.requests.map(\.path) == ["/files/s01e2.mp4", "/files/s01e3.mp4"])
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.header("range") == nil && $0.header("if-match") == Self.tag })
            let repeatResult = try await first.retainNext(titleKey: title.titleKey, after: 1, ordered: queue, source: source,
                                                          selectedLocalCaptions: [2: subtitle])
            #expect(repeatResult == [.alreadyReady(two), .alreadyReady(three)])
            #expect(server.requests.count == 2)
        }
        server.stop()
        let second = try OfflineEpisodeService(cacheParent: p)
        #expect(try await second.policy(for: title.titleKey, source: source).nextCount == 2)
        let playback = try await second.lease(two)
        #expect(playback.identity.mediaID == 2 && playback.mediaURL.isFileURL)
        #expect(try Data(contentsOf: playback.mediaURL) == Self.movie)
        let caption = try #require(playback.subtitleURL)
        #expect(try Data(contentsOf: caption) == Self.srt)
        let asset = AVURLAsset(url: playback.mediaURL)
        let duration = try await asset.load(.duration), video = try await asset.loadTracks(withMediaType: .video)
        #expect(abs(duration.seconds - 1.0) < 0.02 && video.count == 1)
        let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
        #expect(frame.image.width == 32 && frame.image.height == 24)
        await second.release(playback.id)
        let raw = try String(contentsOf: p.appendingPathComponent("FlayerOfflineEpisodes-v1/catalog-v1.json"), encoding: .utf8)
        #expect(!raw.contains("127.0.0.1") && !raw.contains("s01e2") && !raw.contains("picked.srt"))
        #expect(server.requests.count == 2)
        try await second.remove(two); #expect(try Data(contentsOf: subtitle) == Self.srt)
    }

    @Test func mismatchedAndPartialResponsesNeverPublish() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("media"), source = try Self.source(base)
        let store = try OfflineEpisodeService(cacheParent: p)
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
        let cases: [(LoopbackHTTPServer.Response, OfflineEpisodeError)] = [
            (.init(status: 206, headers: ["ETag": Self.tag], body: Self.movie), .partialResponse),
            (.init(headers: ["ETag": "\"other\""], body: Self.movie), .identityChanged),
            (.init(headers: ["ETag": Self.tag], body: Data(repeating: 11, count: Self.movie.count)), .identityChanged),
            (.init(headers: ["ETag": Self.tag], body: Self.movie.prefix(10)), .partialResponse),
            (.init(headers: ["ETag": Self.tag], body: Self.movie + Data([0])), .identityChanged),
            (.init(status: 403), .httpDenied), (.init(status: 412), .identityChanged),
            (.init(headers: ["ETag": Self.tag, "Content-Type": "text/html"], body: Self.movie), .unsupported),
            (.redirect("/another.mp4"), .transferFailed)
        ]
        for (response, expected) in cases {
            server.setRoute { _ in response }
            let res = try await store.retainNext(titleKey: "series", after: 1, ordered: [Self.row(1, base), Self.row(2, base)], source: source)
            #expect(res == [.skipped(2, expected)])
            #expect(await store.inventory().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: p.appendingPathComponent("FlayerOfflineEpisodes-v1").path)
                .allSatisfy { !$0.hasPrefix("stage-") && !$0.hasPrefix("asset-") })
        }
        #expect(server.requests.count == cases.count)
        let wrong = try Self.source(base, version: .init(bytes: Self.movie.count, strongETag: Self.tag))
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: wrong)
        server.setRoute { _ in .init(headers: ["ETag": Self.tag], body: Data(repeating: 0x20, count: Self.movie.count)) }
        #expect(try await store.retainNext(titleKey: "series", after: 1, ordered: [Self.row(1, base), Self.row(2, base)], source: wrong) == [.skipped(2, .unsupported)])
    }

    @Test func pinsLeasesAndExternalOriginalsAreNotEvicted() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("files"), source = try Self.source(base)
        let store = try OfflineEpisodeService(cacheParent: p, limits: .init(quotaBytes: Self.movie.count, perFileBytes: Self.movie.count))
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
        let rows = (1...4).map { Self.row($0, base) }
        let two = try Self.identity(2, source), three = try Self.identity(3, source)
        #expect(try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source) == [.ready(two)])
        try await store.setPinned(true, identity: two)
        #expect(try await store.retainNext(titleKey: "series", after: 2, ordered: rows, source: source) == [.skipped(3, .quota)])
        #expect(await Self.captureError { try await store.remove(two) } == .pinnedOrPlaying)
        try await store.setPinned(false, identity: two)
        let lease = try await store.lease(two)
        #expect(try await store.retainNext(titleKey: "series", after: 2, ordered: rows, source: source) == [.skipped(3, .quota)])
        #expect(server.requests.count == 1)
        await store.release(lease.id)
        #expect(try await store.retainNext(titleKey: "series", after: 2, ordered: rows, source: source) == [.ready(three)])
        #expect(await store.inventory().map(\.identity) == [three])
        #expect(!FileManager.default.fileExists(atPath: lease.mediaURL.path) && server.requests.count == 2)
    }

    @Test func evictionStopsProbingAfterBothBudgetsAndHonorsProtections() throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let movie = p.appendingPathComponent("fixture.mp4")
        try Self.movie.write(to: movie)
        let part = try OfflineEpisodeDisk.mediaPart(movie, digest: Self.hash)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var episodes: [String: OfflineStoredEpisode] = [:]
        for n in 1...OfflineEpisodeLimits.entries {
            let id = OfflineEpisodeIdentity(source: "fixture", locator: "file", mediaID: Int64(n))
            let episode = OfflineStoredEpisode(identity: id, directory: UUID(), version: "v1", media: part,
                                                caption: nil, pinned: n == 2, touched: base.addingTimeInterval(Double(n)))
            episodes[OfflineEpisodeDisk.key(id)] = episode
        }
        let protected = Set(episodes.filter { $0.value.identity.mediaID == 1 }.keys)
        var inspected: [Int64] = []
        func plan(_ bytes: Int, _ count: Int) throws -> [Int64] {
            inspected.removeAll()
            return try OfflineEpisodeService.evictionPlan(in: episodes, protected: protected,
                                                          excessBytes: bytes, excessCount: count) { episode in
                inspected.append(episode.identity.mediaID)
                return episode.identity.mediaID != 3 // unchanged eligibility checks can reject the oldest file
            }.map(\.identity.mediaID)
        }
        #expect(try plan(0, 0).isEmpty)
        #expect(inspected.isEmpty)
        #expect(try plan(Self.movie.count, 0) == [4])
        #expect(inspected == [3, 4])
        #expect(try plan(0, 2) == [4, 5])
        #expect(inspected == [3, 4, 5])
        #expect(try plan(Self.movie.count * 2 + 1, 1) == [4, 5, 6])
        #expect(inspected == [3, 4, 5, 6])
        #expect(throws: OfflineEpisodeError.quota) { _ = try plan(0, episodes.count) }
    }

    @Test func cancellationDuringEvictionProbeDoesNotReturnACommitPlan() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let movie = p.appendingPathComponent("fixture.mp4")
        try Self.movie.write(to: movie)
        let part = try OfflineEpisodeDisk.mediaPart(movie, digest: Self.hash)
        let id = OfflineEpisodeIdentity(source: "fixture", locator: "file", mediaID: 1)
        let entry = OfflineStoredEpisode(identity: id, directory: UUID(), version: "v1", media: part,
                                         caption: nil, pinned: false, touched: Date())
        let probe = Task {
            try OfflineEpisodeService.evictionPlan(in: [OfflineEpisodeDisk.key(id): entry], protected: [],
                                                   excessBytes: 1, excessCount: 0) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        await #expect(throws: CancellationError.self) { try await probe.value }
    }

    @Test func cancellationDuringPartialBodyLeavesNoPlayableOrPartialAsset() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try LoopbackHTTPServer { _ in .init(headers: ["ETag": Self.tag], body: Self.movie, truncatedAfter: 32) }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("private"), source = try Self.source(base)
        let store = try OfflineEpisodeService(cacheParent: p)
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
        let rows = (1...3).map { Self.row($0, base) }, job = UUID()
        let task = Task { try await store.retainNext(jobID: job, titleKey: "series", after: 1, ordered: rows, source: source) }
        for _ in 0..<500 where server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(server.requests.count == 1)
        #expect(await store.inventory().isEmpty)
        #expect(await Self.captureError { _ = try await store.retainNext(titleKey: "series", after: 2, ordered: rows, source: source) } == .busy)
        await store.cancel(jobID: job)
        switch await task.result { case .success: Issue.record("Cancelled file published"); case .failure(let error): #expect(error is CancellationError) }
        server.releaseTruncated()
        #expect(await store.inventory().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: p.appendingPathComponent("FlayerOfflineEpisodes-v1").path)
            .allSatisfy { !$0.hasPrefix("stage-") && !$0.hasPrefix("asset-") })
    }

    @Test func recoveryKeepsForeignFilesRejectsSymlinksAndQuarantinesDamagedPin() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("files"), source = try Self.source(base)
        let two = try Self.identity(2, source)
        let root = p.appendingPathComponent("FlayerOfflineEpisodes-v1")
        let original = p.appendingPathComponent("my-original.srt"); try Self.srt.write(to: original)
        let captionLink = p.appendingPathComponent("not-a-selected-file.srt")
        try FileManager.default.createSymbolicLink(at: captionLink, withDestinationURL: original)
        var media: URL!
        do {
            let a = try OfflineEpisodeService(cacheParent: p)
            try await a.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: "series", source: source)
            let rows = (1...2).map { Self.row($0, base) }
            #expect(try await a.retainNext(titleKey: "series", after: 1, ordered: rows, source: source, selectedLocalCaptions: [2: captionLink]) == [.skipped(2, .captionInvalid)])
            #expect(server.requests.isEmpty)
            #expect(try await a.retainNext(titleKey: "series", after: 1, ordered: rows, source: source) == [.ready(two)])
            try await a.setPinned(true, identity: two)
            let leased = try await a.lease(two); media = leased.mediaURL; await a.release(leased.id)
            #expect(throws: OfflineEpisodeError.busy) { _ = try OfflineEpisodeService(cacheParent: p) }
        }
        let foreign = root.appendingPathComponent("stage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
        let foreignFile = foreign.appendingPathComponent("mine"); try Self.srt.write(to: foreignFile)
        let stage: URL, unpublishedReady: URL
        do {
            let d = try OfflineEpisodeDisk(parent: p); stage = try d.start(UUID())
            try Self.movie.write(to: stage.appendingPathComponent("media.mp4"))
            let orphanID = UUID(), ready = try d.start(orphanID)
            try Self.movie.write(to: ready.appendingPathComponent("media.mp4")); try d.publish(orphanID)
            unpublishedReady = d.directory(orphanID, temporary: false)
        }
        let sameSize = Data(repeating: 1, count: Self.movie.count); try sameSize.write(to: media)
        let b = try OfflineEpisodeService(cacheParent: p)
        let inventory = await b.inventory()
        #expect(inventory.count == 1 && inventory[0].isPinned && !inventory[0].isPlayable)
        #expect(await Self.captureError { _ = try await b.lease(two) } == .corruptAsset)
        #expect(FileManager.default.fileExists(atPath: media.path))
        #expect(!FileManager.default.fileExists(atPath: stage.path) && !FileManager.default.fileExists(atPath: unpublishedReady.path))
        #expect(try Data(contentsOf: original) == Self.srt)
        #expect(try Data(contentsOf: foreignFile) == Self.srt)
    }

    @Test func personalDAVUsesOneMetadataRequestAndOneWholeGET() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try LoopbackHTTPServer { req in
            if req.method == "PROPFIND" {
                let xml = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/dav/s01e2.mp4</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(Self.movie.count)</D:getcontentlength><D:getetag>\(Self.tag)</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data(xml.utf8))
            }
            return .init(headers: ["ETag": Self.tag, "Content-Type": "video/mp4"], body: Self.movie)
        }; defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav")
        let client = WebDAVClient(baseURL: base, authorization: { _ in nil })
        let grant = try OfflinePersonalFileSource.personalWebDAV(id: UUID(), client: client, permission: .clearPersonalFileExport)
        let store = try OfflineEpisodeService(cacheParent: p)
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: grant)
        let result = try await store.retainNext(titleKey: "series", after: 1, ordered: [Self.row(1, base), Self.row(2, base)], source: grant)
        #expect(result == [.ready(try Self.identity(2, grant))])
        #expect(server.requests.map(\.method) == ["PROPFIND", "GET"])
        #expect(server.requests.map(\.path) == ["/dav/s01e2.mp4", "/dav/s01e2.mp4"])
    }

    @Test func permissionAndOversizedFileFailBeforeAByteIsRequested() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("media")
        let source = try Self.source(base), store = try OfflineEpisodeService(cacheParent: p, limits: .init(quotaBytes: 6000, perFileBytes: 100))
        try await store.setPolicy(.init(nextCount: 1), for: "s", source: source)
        let refs = [Self.row(1, base), Self.row(2, base)]
        #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: refs, source: source) == [.skipped(2, .quota)])
        #expect(server.requests.isEmpty)
        #expect(await store.inventory().isEmpty)
    }

    @Test func chunkedWholeBodyWithDigestOnlyIsAcceptedButExpiredSourcePhaseDoesNotTriggerFallback() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "video/mp4"], body: Self.movie, chunked: true) }
        defer { server.stop() }
        let base = try await server.start().appendingPathComponent("files")
        let source = try Self.source(base, version: .init(bytes: Self.movie.count, sha256: Self.hash))
        let store = try OfflineEpisodeService(cacheParent: p); let refs = [Self.row(1, base), Self.row(2, base)]
        try await store.setPolicy(.init(nextCount: 1), for: "s", source: source)
        #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: refs, source: source) == [.ready(try Self.identity(2, source))])
        #expect(server.requests.count == 1 && server.requests.first?.header("if-match") == nil)
        let refused = try OfflinePersonalFileSource(id: UUID(), savedDirectory: base, permission: .clearPersonalFileExport,
                                                    version: { _ in throw OfflineEpisodeError.identityUnavailable })
        try await store.setPolicy(.init(nextCount: 1), for: "s", source: refused)
        #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: refs, source: refused) == [.skipped(2, .identityUnavailable)])
        #expect(server.requests.count == 1)
    }

    @Test func recoveryNeverAdoptsAnUnmarkedParentOrDeletesItOnError() throws {
        let parent = try Self.parent(); defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("FlayerOfflineEpisodes-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let privateOriginal = root.appendingPathComponent("family.mp4")
        try Self.movie.write(to: privateOriginal)
        #expect(throws: OfflineEpisodeError.storeUnavailable) { _ = try OfflineEpisodeService(cacheParent: parent) }
        #expect(try Data(contentsOf: privateOriginal) == Self.movie)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["family.mp4"])
    }

    @Test func davMetadataNeitherFollowsRedirectsNorSendsCredentialsOverLoopbackHTTP() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try LoopbackHTTPServer { _ in .redirect("/outside-secret/manifest") }; defer { server.stop() }
        let base = try await server.start().appendingPathComponent("dav"), rows = [Self.row(1, base), Self.row(2, base)]
        let store = try OfflineEpisodeService(cacheParent: p)
        let direct = try OfflinePersonalFileSource.personalWebDAV(id: UUID(), client: WebDAVClient(baseURL: base, authorization: { _ in nil }), permission: .clearPersonalFileExport)
        try await store.setPolicy(.init(nextCount: 1), for: "s", source: direct)
        #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: rows, source: direct) == [.skipped(2, .identityUnavailable)])
        #expect(server.requests.map(\.path) == ["/dav/s01e2.mp4"])
        let credential = try OfflinePersonalFileSource.personalWebDAV(id: UUID(), client: WebDAVClient(baseURL: base, authorization: { _ in "Synthetic fixture, not a credential" }), permission: .clearPersonalFileExport)
        try await store.setPolicy(.init(nextCount: 1), for: "s", source: credential)
        #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: rows, source: credential) == [.skipped(2, .permissionRequired)])
        #expect(server.requests.count == 1)
    }

    @Test func replacingAnUnpinnedManagedFileDoesNotAuthorizeDeletingTheReplacement() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let base = try await server.start().appendingPathComponent("files"), source = try Self.source(base)
        let rows = (1...3).map { Self.row($0, base) }, two = try Self.identity(2, source)
        let limits = OfflineEpisodeLimits(quotaBytes: Self.movie.count, perFileBytes: Self.movie.count)
        let file: URL
        do {
            let store = try OfflineEpisodeService(cacheParent: p, limits: limits)
            try await store.setPolicy(.init(nextCount: 1), for: "s", source: source)
            #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: rows, source: source) == [.ready(two)])
            let lease = try await store.lease(two); file = lease.mediaURL; await store.release(lease.id)
        }
        let replacement = Data(repeating: 0x7e, count: Self.movie.count); try replacement.write(to: file, options: .atomic)
        let reopened = try OfflineEpisodeService(cacheParent: p, limits: limits)
        let entries = await reopened.inventory()
        #expect(entries.count == 1 && !entries[0].isPinned && !entries[0].isPlayable)
        #expect(try await reopened.retainNext(titleKey: "s", after: 1, ordered: rows, source: source) == [.skipped(2, .corruptAsset)])
        #expect(try await reopened.retainNext(titleKey: "s", after: 2, ordered: rows, source: source) == [.skipped(3, .quota)])
        #expect(await Self.captureError { try await reopened.remove(two) } == .corruptAsset)
        #expect(try Data(contentsOf: file) == replacement && server.requests.count == 1)
    }

    @Test func selectedSubtitleMustHaveAParseableCueBeforeAnyDownloadBegins() async throws {
        let p = try Self.parent(); defer { try? FileManager.default.removeItem(at: p) }
        let server = try Self.server(); defer { server.stop() }
        let root = try await server.start().appendingPathComponent("files"), source = try Self.source(root)
        let store = try OfflineEpisodeService(cacheParent: p), bad = p.appendingPathComponent("broken.vtt")
        try Data("junk --> junk".utf8).write(to: bad)
        try await store.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: "s", source: source)
        let refs = [Self.row(1, root), Self.row(2, root)]
        #expect(try await store.retainNext(titleKey: "s", after: 1, ordered: refs, source: source,
                                         selectedLocalCaptions: [2: bad]) == [.skipped(2, .captionInvalid)])
        #expect(server.requests.isEmpty)
    }

    @Test @MainActor func gapGSavedWebDAVExportIsOptInLocalAccountScopedAndRevocable() throws {
        let root = try Self.parent()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(UUID().uuidString)
        let prefs = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        let server = FlayerWebDAVServer(name: "时轨之门", baseURL: URL(string: "https://g5.invalid/a")!, userName: "")
        let ref = Self.row(2, server.baseURL)
        #expect(throws: OfflineEpisodeError.notFound) {
            try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        }
        prefs.value.webDAVServers = [server]
        #expect(prefs.offlineExportPermission(for: server) == .playbackOnly)
        #expect(throws: OfflineEpisodeError.disabled) { _ = try prefs.offlineSource(for: server) }
        #expect(throws: OfflineEpisodeError.disabled) {
            try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        }
        prefs.value.vodEnabled = true
        #expect(throws: OfflineEpisodeError.permissionRequired) { _ = try prefs.offlineSource(for: server) }
        try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        let export = try prefs.offlineSource(for: server)
        #expect(export.isEligible(ref))
        let reloaded = FlayerPreferencesStore(fileURL: file, mediaServerTokens: MemoryMediaServerTokenStore())
        #expect(reloaded.offlineExportPermission(for: server) == .clearPersonalFileExport)
        #expect(try reloaded.offlineSource(for: server).scope == export.scope)
        let portable = root.appendingPathComponent(UUID().uuidString)
        try prefs.export(to: portable)
        let data = try Data(contentsOf: portable)
        #expect(!String(decoding: data, as: UTF8.self).contains("offlineWebDAVGrants"))
        #expect(!String(decoding: data, as: UTF8.self).contains(server.offlineExportBinding))
        var changed = server
        changed.baseURL = URL(string: "https://g5.invalid/b")!
        #expect(prefs.offlineExportPermission(for: changed) == .playbackOnly)
        #expect(throws: OfflineEpisodeError.permissionRequired) { _ = try prefs.offlineSource(for: changed) }
        prefs.value.vodEnabled = false
        #expect(!export.isEligible(ref))
        prefs.value.vodEnabled = true
        #expect(!export.isEligible(ref))
        let current = try prefs.offlineSource(for: server)
        try prefs.setOfflineExportPermission(.playbackOnly, for: server)
        #expect(!current.isEligible(ref))
        try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        let previous = try prefs.offlineSource(for: server)
        changed = server
        changed.userName = "g5"
        prefs.value.webDAVServers = [changed]
        #expect(!previous.isEligible(ref))
        #expect(prefs.offlineExportPermission(for: changed) == .playbackOnly)
        try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: changed)
        let replacement = try prefs.offlineSource(for: changed)
        #expect(replacement.scope != previous.scope)
        prefs.value.webDAVServers = []
        prefs.value.webDAVServers = [changed]
        #expect(!replacement.isEligible(ref))
        #expect(prefs.offlineExportPermission(for: changed) == .playbackOnly)
    }

    @Test func gapGEligibilityDoesNotFetchDataAndEveryFailureIsLocalized() throws {
        let root = URL(string: "https://g5.invalid/a")!
        let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: root, permission: .clearPersonalFileExport,
                                                   version: { _ in Issue.record("Unexpected lookup"); throw OfflineEpisodeError.disabled },
                                                   authorization: { _ in Issue.record("Unexpected authorization"); return nil })
        #expect(source.isEligible(Self.row(2, root)))
        #expect(!source.isEligible(Self.row(0, root)))
        for bad in ["https://g5.invalid/ab/2.mp4", "https://g5.invalid/a/2.mp4?x=1", "https://g5.invalid/a/2.mp4/",
                    "https://g5.invalid/a/%2e%2e/2.mp4", "https://g5.invalid/a/2.m3u8", "https://g6.invalid/a/2.mp4"] {
            #expect(!source.isEligible(.init(mediaID: 2, url: URL(string: bad)!)))
        }
        let failures: [OfflineEpisodeError] = [
            .disabled, .invalidPolicy, .permissionRequired, .unsupported, .unknownCurrent, .ambiguousIdentity,
            .identityUnavailable, .identityChanged, .partialResponse, .httpDenied, .transferFailed, .corruptAsset,
            .quota, .busy, .pinnedOrPlaying, .notFound, .storeUnavailable, .captionInvalid, .cancelled
        ]
        for error in failures {
            let message = try #require(error.errorDescription)
            #expect(!message.isEmpty && message != error.rawValue && error.localizedDescription == message)
        }
    }

    @Test func gapGPrefetchSeriesUsesOpaqueStableIDsAndDoesNotInferSensitiveLabels() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let root = URL(string: "https://g5.invalid/a")!
        let a = try Self.source(root), b = try Self.source(root)
        let key = "g5-private-key"
        var savedID = ""
        do {
            let first = try OfflineEpisodeService(cacheParent: p)
            try await first.setPolicy(.init(nextCount: 3), for: key, source: a)
            let original = await first.prefetchSeries()
            #expect(original.count == 1 && original.first?.displayTitle == nil)
            savedID = try #require(original.first?.id)
            #expect(savedID.count == 64 && !savedID.contains(key))
            try await first.setPolicy(.init(nextCount: 1), for: key, source: a, displayTitle: "晴空物语")
            try await first.setPolicy(.init(nextCount: 2), for: key, source: a)
            for bad in ["https://g5.invalid/secret", "/a/b", "Bearer secret", "x\ny", String(repeating: "a", count: 193)] {
                try await first.setPolicy(.init(nextCount: 4), for: key, source: b, displayTitle: bad)
                let rows = await first.prefetchSeries()
                #expect(rows.count == 2)
                #expect(rows.first { $0.id != savedID }?.displayTitle == nil)
            }
        }
        let reopened = try OfflineEpisodeService(cacheParent: p)
        let rows = await reopened.prefetchSeries()
        #expect(rows.map(\.id) == rows.map(\.id).sorted())
        let named = try #require(rows.first { $0.id == savedID })
        #expect(named.displayTitle == "晴空物语" && named.policy.nextCount == 2)
        try await reopened.disablePrefetch(id: savedID)
        #expect(try await reopened.policy(for: key, source: a).nextCount == 0)
        #expect(try await reopened.policy(for: key, source: b).nextCount == 4)
        await #expect(throws: OfflineEpisodeError.notFound) { try await reopened.disablePrefetch(id: savedID) }
        try await reopened.setPolicy(.init(), for: key, source: b)
        #expect(await reopened.prefetchSeries().isEmpty)
    }

    @Test func gapGSummaryTracksActiveSeriesAndDisableCancelsBeforeTransfer() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let root = URL(string: "https://g5.invalid/a")!
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: root, permission: .clearPersonalFileExport,
                                                   version: { _ in
            signal.yield(())
            try await Task.sleep(for: .seconds(8))
            throw OfflineEpisodeError.transferFailed
        })
        let service = try OfflineEpisodeService(cacheParent: p)
        try await service.setPolicy(.init(nextCount: 1), for: "g5", source: source)
        let series = await service.prefetchSeries()
        let id = try #require(series.first?.id)
        let jobID = UUID()
        let pending = Task {
            defer { signal.finish() }
            return try await service.retainNext(jobID: jobID, titleKey: "g5", after: 1,
                                                ordered: [Self.row(1, root), Self.row(2, root)], source: source)
        }
        defer { pending.cancel() }
        for await _ in entered { break }
        let active = await service.summary()
        #expect(active.activeJobID == jobID && active.activeSeriesID == id)
        try await service.disablePrefetch(id: id)
        await #expect(throws: CancellationError.self) { _ = try await pending.value }
        let ended = await service.summary()
        #expect(ended.activeJobID == nil && ended.activeSeriesID == nil && ended.episodeCount == 0)
    }

    private final class EpisodeFixture: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if let url = request.url, url.host == "g5.invalid", request.httpMethod == "PROPFIND" {
                let xml = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>\(url.path)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(OfflineEpisodeTests.movie.count)</D:getcontentlength><D:getetag>\(OfflineEpisodeTests.tag)</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
                let response = HTTPURLResponse(url: url, statusCode: 207, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/xml"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(xml.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            guard let url = request.url, url.host == "g5.invalid", request.httpMethod == "GET" else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            let bytes = OfflineEpisodeTests.movie
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "video/mp4", "Content-Length": String(bytes.count), "ETag": OfflineEpisodeTests.tag
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }


    private static func memorySource() throws -> OfflinePersonalFileSource {
        let version = try OfflineFileVersion(bytes: movie.count, strongETag: tag, sha256: hash)
        return try OfflinePersonalFileSource(id: UUID(), savedDirectory: URL(string: "https://g5.invalid/a/")!,
            permission: .clearPersonalFileExport, version: { _ in version }, authorization: { _ in nil }, configuration: {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [EpisodeFixture.self]
                return config
            })
    }

    @MainActor @Test func be2CurrentSubtitleSelectsOnlyUnambiguousSiblingEpisodes() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let prefs = FlayerPreferencesStore(fileURL: p.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = true
        prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        prefs.offlineWebDAVConfiguration = {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [EpisodeFixture.self]
            return cfg
        }
        let server = FlayerWebDAVServer(name: "时轨之门", baseURL: URL(string: "https://g5.invalid/a/")!, userName: "") // l10n-ignore
        prefs.value.webDAVServers = [server]
        try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        let source = try prefs.offlineSource(for: server)
        let files = (1...5).map { n in
            TitleDetailFile(id: Int64(n), url: Self.row(n, source.root).url, title: "E0\(n)", season: 1, episode: n)
        }
        let title = TitleDetailLocal(titleKey: "series", displayTitle: "星环战记", kind: .series, files: files, preferredFileID: 1) // l10n-ignore
        let chosen = p.appendingPathComponent("星环战记.S01E01.zh.srt") // l10n-ignore
        try Self.srt.write(to: chosen)
        let next = Data("1\n00:00:00,000 --> 00:00:00,900\nE02\n".utf8)
        try next.write(to: p.appendingPathComponent("星环战记.S01E02.zh.srt")) // l10n-ignore
        let nested = p.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Self.srt.write(to: nested.appendingPathComponent("星环战记.S01E03.zh.srt")) // l10n-ignore
        for name in ["星环战记.S01E03.en.srt", "星环战记.S02E03.zh.srt", "晴空物语.S01E03.zh.srt", // l10n-ignore
                     "星环战记.S01E04.zh.srt", "星环战记.S01E04.zh.vtt"] { // l10n-ignore
            try Self.srt.write(to: p.appendingPathComponent(name))
        }
        let vtt = Data("WEBVTT\n\n00:00:00.000 --> 00:00:00.900\nE05\n".utf8)
        try vtt.write(to: p.appendingPathComponent("星环战记.S01E05.zh.vtt")) // l10n-ignore
        let controller = OfflineEpisodesController(preferences: { prefs }, cacheParent: { p }, selectedCaption: { _ in chosen })
        try await controller.setPolicy(.init(nextCount: 4, includeSelectedCaptions: true), for: title, playing: files[0].url)
        controller.retain(title: title, playing: files[0].url)
        await controller.waitForItemChange()
        let job = try #require(controller.job)
        try #require(job.done == 4 && job.skipped.isEmpty && job.failure == nil)
        let store = try controller.service()
        let ids = try (2...5).map { try Self.identity($0, source) }
        for (i, id) in ids.enumerated() {
            let lease = try await store.lease(id)
            let data = try lease.subtitleURL.map { try Data(contentsOf: $0) }
            await store.release(lease.id)
            let expected: Data? = i == 0 ? next : (i == 3 ? vtt : nil)
            #expect(data == expected)
        }
    }

    // Only a whole store-owned directory may reach this sink. Keep it beside the test store.
    private static func scratchTrash(_ p: URL) throws -> OfflineEpisodeDisk.IO {
        let trash = p.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        let store = p.resolvingSymlinksInPath().appendingPathComponent(OfflineEpisodeDisk.storeFolder)
        return .init(trash: { source in
            guard source.deletingLastPathComponent().standardizedFileURL.path == store.standardizedFileURL.path else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.moveItem(at: source, to: trash.appendingPathComponent(source.lastPathComponent))
        }, volumeFree: { 2_147_483_648 })
    }

    @MainActor @Test(arguments: ["damaged", "extra"])
    func be3ConfirmedRemovalTrashesResidualFolderAndItsFinderFiles(_ kind: String) async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let io = try Self.scratchTrash(p)
        let prefs = FlayerPreferencesStore(fileURL: p.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.vodEnabled = true
        prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        let controller = OfflineEpisodesController(preferences: { prefs }, cacheParent: { p })
        let store = try OfflineEpisodeDisk.$injectedIO.withValue(io) { try controller.service() }
        let source = try Self.memorySource(), id = try Self.identity(2, source)
        let rows = (1...2).map { Self.row($0, source.root) }
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
        let first = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source)
        try #require(first == [.ready(id)])
        let lease = try await store.lease(id)
        await store.release(lease.id)
        let dir = lease.mediaURL.deletingLastPathComponent()
        let name = kind == "damaged" ? "media.mp4" : "other.txt"
        let residual = Data(repeating: 11, count: Self.movie.count)
        try residual.write(to: dir.appendingPathComponent(name), options: .atomic)
        try Data([45]).write(to: dir.appendingPathComponent(".DS_Store"))
        try Data([46]).write(to: dir.appendingPathComponent("._keep"))
        try await store.remove(id)
        #expect(await store.inventory().isEmpty)
        #expect(await store.summary().usedBytes == 0)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        let contents = try FileManager.default.contentsOfDirectory(at: p.appendingPathComponent("trash"), includingPropertiesForKeys: nil)
        try #require(contents.count == 1)
        let kept = contents[0]
        #expect(try Data(contentsOf: kept.appendingPathComponent(name)) == residual)
        #expect(try Data(contentsOf: kept.appendingPathComponent(".DS_Store")) == Data([45]))
        #expect(try Data(contentsOf: kept.appendingPathComponent("._keep")) == Data([46]))
        if kind == "extra" { #expect(!FileManager.default.fileExists(atPath: kept.appendingPathComponent("media.mp4").path)) }
    }

    @Test(arguments: [false, true])
    func be3StartupTrashesOwnedOrphanButNeverItsUnmarkedNeighbor(retained: Bool) async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let io = try Self.scratchTrash(p)
        let root: URL
        do {
            let disk = try OfflineEpisodeDisk(parent: p)
            root = disk.root
            let id = UUID(), stage = try disk.start(id)
            try Self.movie.write(to: stage.appendingPathComponent("media.mp4"))
            try Self.srt.write(to: stage.appendingPathComponent("extra"))
            try disk.publish(id)
            if retained {
                try FileManager.default.moveItem(at: disk.directory(id, temporary: false),
                                                to: root.appendingPathComponent("retained-" + id.uuidString))
            }
        }
        let neighbor = root.appendingPathComponent("retained-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: neighbor, withIntermediateDirectories: false)
        try Self.srt.write(to: neighbor.appendingPathComponent("user"))
        let store = try OfflineEpisodeDisk.$injectedIO.withValue(io) { try OfflineEpisodeService(cacheParent: p) }
        #expect(await store.summary().usedBytes == 0)
        #expect(try Data(contentsOf: neighbor.appendingPathComponent("user")) == Self.srt)
        let trash = try FileManager.default.contentsOfDirectory(at: p.appendingPathComponent("trash"), includingPropertiesForKeys: nil)
        try #require(trash.count == 1)
        #expect(try Data(contentsOf: trash[0].appendingPathComponent("media.mp4")) == Self.movie)
        #expect(try Data(contentsOf: trash[0].appendingPathComponent("extra")) == Self.srt)
    }

    @Test(arguments: [false, true])
    func be3UnavailableTrashCostsDiskSpaceNotQuota(enoughSpace: Bool) async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let root: URL
        do {
            let disk = try OfflineEpisodeDisk(parent: p)
            root = disk.root
            let id = UUID(), stage = try disk.start(id)
            try Self.movie.write(to: stage.appendingPathComponent("media.mp4"))
            try disk.publish(id)
        }
        let limits = OfflineEpisodeLimits(quotaBytes: Self.movie.count, minimumFreeBytes: 1)
        // The volume reports actual free bytes, already net of the retained file. Never count it twice.
        let free = Self.movie.count + (enoughSpace ? 1 : 0)
        let io = OfflineEpisodeDisk.IO(trash: { _ in throw CocoaError(.fileWriteNoPermission) }, volumeFree: { free })
        let store = try OfflineEpisodeDisk.$injectedIO.withValue(io) { try OfflineEpisodeService(cacheParent: p, limits: limits) }
        let summary = await store.summary()
        #expect(summary.usedBytes == 0 && summary.volumeFreeBytes == free)
        let retained = try #require(try FileManager.default.subpathsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix("retained-") && $0.hasSuffix("/media.mp4") })
        let source = try Self.memorySource(), id = try Self.identity(2, source)
        let rows = (1...2).map { Self.row($0, source.root) }
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
        let saved = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source)
        let expected: [OfflineEpisodeOutcome] = enoughSpace ? [.ready(id)] : [.skipped(2, .quota)]
        #expect(saved == expected)
        #expect(try Data(contentsOf: root.appendingPathComponent(retained)) == Self.movie)
    }

    @Test func be3EvictionRechecksAvailableSpaceBeforeStartingAnotherGET() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let limits = OfflineEpisodeLimits(quotaBytes: Self.movie.count, minimumFreeBytes: 1)
        let source = try Self.memorySource(), id = try Self.identity(2, source)
        let rows = (1...3).map { Self.row($0, source.root) }
        do {
            let store = try OfflineEpisodeService(cacheParent: p, limits: limits)
            try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
            let saved = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source)
            try #require(saved == [.ready(id)])
        }
        let requested = p.appendingPathComponent("requested")
        let monitored = try OfflinePersonalFileSource(id: UUID(), savedDirectory: source.root,
            permission: .clearPersonalFileExport, version: source.versionLookup,
            authorization: { _ in try Data([1]).write(to: requested); return nil }, configuration: source.configuration)
        // An open descriptor or another writer prevents any of the expected space becoming available.
        let io = OfflineEpisodeDisk.IO(trash: { _ in throw CocoaError(.fileWriteNoPermission) }, volumeFree: { Self.movie.count })
        let reopened = try OfflineEpisodeDisk.$injectedIO.withValue(io) { try OfflineEpisodeService(cacheParent: p, limits: limits) }
        try await reopened.setPolicy(.init(nextCount: 1), for: "series", source: monitored)
        let saved = try await reopened.retainNext(titleKey: "series", after: 2, ordered: rows, source: monitored)
        #expect(saved == [.skipped(3, .quota)])
        #expect(!FileManager.default.fileExists(atPath: requested.path))
        #expect(await reopened.inventory().isEmpty)
    }

    @Test func be3FailedVictimDoesNotStopOtherRetirementsOrLoseItsJournal() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let limits = OfflineEpisodeLimits(quotaBytes: 2 * Self.movie.count, minimumFreeBytes: 0)
        let source = try Self.memorySource()
        let rows = (1...4).map { Self.row($0, source.root) }
        let root = p.appendingPathComponent(OfflineEpisodeDisk.storeFolder)
        let checkpoint = p.appendingPathComponent("victim")
        let io = OfflineEpisodeDisk.IO(trash: { _ in throw CocoaError(.fileWriteNoPermission) },
                                       volumeFree: { 2_147_483_648 }, beforeRetire: { dir in
            // Lose ownership between the durable journal and cleanup of the first victim only.
            guard (try? OfflineEpisodeDisk.writeNew(Data(dir.lastPathComponent.utf8), checkpoint)) != nil else { return }
            try? Data("foreign".utf8).write(to: dir.appendingPathComponent(".owner"), options: .atomic)
        })
        do {
            let store = try OfflineEpisodeDisk.$injectedIO.withValue(io) { try OfflineEpisodeService(cacheParent: p, limits: limits) }
            let policy = OfflineEpisodePolicy(nextCount: 2, includeSelectedCaptions: true)
            try await store.setPolicy(policy, for: "series", source: source)
            let first = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source)
            let ids = try [2, 3].map { try Self.identity($0, source) }
            try #require(first == ids.map { OfflineEpisodeOutcome.ready($0) })
            let caption = p.appendingPathComponent("S01E04.srt")
            try Self.srt.write(to: caption)
            let last = try await store.retainNext(titleKey: "series", after: 3, ordered: rows, source: source,
                                                  selectedLocalCaptions: [4: caption])
            #expect(last == [.skipped(4, .storeUnavailable)])
            let blocked = try String(contentsOf: checkpoint, encoding: .utf8)
            let assets = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("asset-") }
            #expect(assets == [blocked])
            let failed = root.appendingPathComponent(blocked)
            #expect(try Data(contentsOf: failed.appendingPathComponent("media.mp4")) == Self.movie)
            try await store.setPolicy(policy, for: "other", source: source)
            let data = try Data(contentsOf: root.appendingPathComponent("catalog-v1.json"))
            let catalog = try JSONDecoder().decode(OfflineEpisodeCatalog.self, from: data)
            #expect(catalog.retiring?.map { "asset-" + $0.directory.uuidString } == [blocked])
            let owner = try Data(contentsOf: root.appendingPathComponent(".offline-owner"))
            try owner.write(to: failed.appendingPathComponent(".owner"), options: .atomic)
        }
        let resumed = try OfflineEpisodeService(cacheParent: p, limits: limits)
        #expect(await resumed.inventory().isEmpty)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("asset-") })
        let data = try Data(contentsOf: root.appendingPathComponent("catalog-v1.json"))
        let catalog = try JSONDecoder().decode(OfflineEpisodeCatalog.self, from: data)
        #expect(catalog.retiring == nil)
    }

    // For the three legacy recovery fixtures, model available bytes from the files
    // that actually survived. The volume, not the list of playable episodes, pays for them.
    private static let simulatedFree = 2_147_483_648
    private static func unavailableTrash(in parent: URL) -> OfflineEpisodeDisk.IO {
        let root = parent.appendingPathComponent(OfflineEpisodeDisk.storeFolder)
        return .init(trash: { _ in throw CocoaError(.fileWriteNoPermission) }, volumeFree: {
            let fm = FileManager.default
            var available = Self.simulatedFree
            for dir in try fm.contentsOfDirectory(atPath: root.path) where dir.hasPrefix("retained-") {
                let folder = root.appendingPathComponent(dir)
                for file in try fm.contentsOfDirectory(atPath: folder.path) where file != ".owner" {
                    let handle = try OfflineEpisodeDisk.regular(folder.appendingPathComponent(file))
                    defer { try? handle.close() }
                    available -= Int(try OfflineEpisodeDisk.stamp(handle).bytes)
                }
            }
            return available
        })
    }

    @MainActor @Test(arguments: ["metadata", "changed", "missing", "extra"])
    func be2ConfirmedRemovalPreservesOnlyUnownedFiles(damage: String) async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let prefs = FlayerPreferencesStore(fileURL: p.appendingPathComponent("preferences.json"))
        prefs.value.vodEnabled = true
        prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        let controller = OfflineEpisodesController(preferences: { prefs }, cacheParent: { p })
        let store = try OfflineEpisodeDisk.$injectedIO.withValue(Self.unavailableTrash(in: p)) { try controller.service() }
        let source = try Self.memorySource()
        let rows = (1...3).map { Self.row($0, source.root) }, two = try Self.identity(2, source)
        let caption = p.appendingPathComponent("E02.srt")
        try Self.srt.write(to: caption)
        try await store.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: "series", source: source)
        let stored = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source,
                                                selectedLocalCaptions: [2: caption])
        try #require(stored == [.ready(two)])
        let lease = try await store.lease(two)
        let d = lease.mediaURL.deletingLastPathComponent(), root = d.deletingLastPathComponent()
        let subtitle = try #require(lease.subtitleURL)
        let replacement = Data("preserve this file".utf8)
        switch damage {
        case "changed": try replacement.write(to: subtitle, options: .atomic)
        case "missing": try FileManager.default.removeItem(at: subtitle)
        case "extra": try replacement.write(to: d.appendingPathComponent("other.txt"))
        default:
            try Data([1]).write(to: d.appendingPathComponent(".DS_Store"))
            try Data([2]).write(to: d.appendingPathComponent("._media.mp4"))
        }
        await #expect(throws: OfflineEpisodeError.pinnedOrPlaying) { try await store.remove(two) }
        try await store.setPinned(true, identity: two)
        await store.release(lease.id)
        await #expect(throws: OfflineEpisodeError.pinnedOrPlaying) { try await store.remove(two) }
        try await store.setPinned(false, identity: two)
        try await store.remove(two)
        #expect(await store.inventory().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: d.path))
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        #expect(!files.contains { $0.hasSuffix("/media.mp4") })
        if damage == "changed" || damage == "extra" {
            let name = damage == "changed" ? "caption.srt" : "other.txt"
            let path = try #require(files.first { $0.hasSuffix("/" + name) })
            #expect(try Data(contentsOf: root.appendingPathComponent(path)) == replacement)
            let summary = await store.summary()
            #expect(summary.usedBytes == 0)
            #expect(summary.volumeFreeBytes == Self.simulatedFree - replacement.count)
        } else {
            #expect(await store.summary().usedBytes == 0)
        }
        let three = try Self.identity(3, source)
        let saved = try await store.retainNext(titleKey: "series", after: 2, ordered: rows, source: source)
        #expect(saved == [.ready(three)])
    }

    @Test func be2InterruptedRetirementCannotBlockNextDownload() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let id = UUID(), root: URL, orphan: URL
        do {
            let disk = try OfflineEpisodeDisk(parent: p)
            root = disk.root
            let dir = try disk.start(id)
            try Self.movie.write(to: dir.appendingPathComponent("media.mp4"))
            try Self.srt.write(to: dir.appendingPathComponent("other.txt"))
            try disk.publish(id)
            orphan = disk.directory(id, temporary: false)
            // A previous process saved a catalog with no reference, then stopped before cleanup.
            try disk.save(OfflineEpisodeCatalog())
        }
        let store = try OfflineEpisodeDisk.$injectedIO.withValue(Self.unavailableTrash(in: p)) {
            try OfflineEpisodeService(cacheParent: p)
        }
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        let summary = await store.summary()
        #expect(summary.usedBytes == 0)
        #expect(summary.volumeFreeBytes == Self.simulatedFree - Self.movie.count - Self.srt.count)
        let source = try Self.memorySource(), two = try Self.identity(2, source)
        try await store.setPolicy(.init(nextCount: 1), for: "series", source: source)
        let rows = (1...2).map { Self.row($0, source.root) }
        let saved = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source)
        #expect(saved == [.ready(two)])
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        let extra = try #require(files.first { $0.hasSuffix("/other.txt") })
        #expect(try Data(contentsOf: root.appendingPathComponent(extra)) == Self.srt)
        let media = try #require(files.first { $0.hasPrefix("retained-") && $0.hasSuffix("/media.mp4") })
        #expect(try Data(contentsOf: root.appendingPathComponent(media)) == Self.movie)
    }

    @Test func be2ReopenResumesStampedRemovalWithoutDeletingReplacement() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let source = try Self.memorySource(), two = try Self.identity(2, source)
        let rows = (1...3).map { Self.row($0, source.root) }
        let replacement = Data(repeating: 88, count: Self.srt.count), root: URL
        do {
            let store = try OfflineEpisodeService(cacheParent: p)
            let caption = p.appendingPathComponent("E02.srt")
            try Self.srt.write(to: caption)
            try await store.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: "series", source: source)
            let saved = try await store.retainNext(titleKey: "series", after: 1, ordered: rows, source: source,
                                                   selectedLocalCaptions: [2: caption])
            try #require(saved == [.ready(two)])
        }
        do {
            let disk = try OfflineEpisodeDisk(parent: p)
            root = disk.root
            var c = try disk.load()
            let removed = c.episodes.removeValue(forKey: OfflineEpisodeDisk.key(two))
            let retired = try #require(removed)
            let d = disk.directory(retired.directory, temporary: false)
            try replacement.write(to: d.appendingPathComponent("caption.srt"), options: .atomic)
            try disk.save(c, retiring: [retired])
            // Simulate exiting between the catalogue commit and stamped cleanup.
        }
        let reopened = try OfflineEpisodeDisk.$injectedIO.withValue(Self.unavailableTrash(in: p)) {
            try OfflineEpisodeService(cacheParent: p)
        }
        #expect(await reopened.inventory().isEmpty)
        let summary = await reopened.summary()
        #expect(summary.usedBytes == 0)
        #expect(summary.volumeFreeBytes == Self.simulatedFree - replacement.count)
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        #expect(!files.contains { $0.hasSuffix("/media.mp4") })
        let path = try #require(files.first { $0.hasPrefix("retained-") && $0.hasSuffix("/caption.srt") })
        #expect(try Data(contentsOf: root.appendingPathComponent(path)) == replacement)
        let retained = root.appendingPathComponent(path).deletingLastPathComponent()
        let entries = try FileManager.default.contentsOfDirectory(atPath: retained.path).sorted()
        #expect(entries == [".owner", "caption.srt"])
        let saved = try await reopened.retainNext(titleKey: "series", after: 2, ordered: rows, source: source)
        let three = try Self.identity(3, source)
        #expect(saved == [.ready(three)])
    }

    @Test func extraRecognisedFilesSurviveRemovalReplacementAndEviction() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let root = URL(string: "https://g5.invalid/a")!
        let version = try OfflineFileVersion(bytes: Self.movie.count, strongETag: Self.tag, sha256: Self.hash)
        let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: root, permission: .clearPersonalFileExport,
                                                   version: { _ in version }, authorization: { _ in nil }, configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [EpisodeFixture.self]
            return configuration
        })
        let limits = OfflineEpisodeLimits(quotaBytes: Self.movie.count, perFileBytes: Self.movie.count, minimumFreeBytes: 0)
        let service = try OfflineEpisodeService(cacheParent: p, limits: limits)
        let rows = (1...3).map { Self.row($0, root) }
        let two = try Self.identity(2, source)
        try await service.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: "g5", source: source)
        let initial = try await service.retainNext(titleKey: "g5", after: 1, ordered: rows, source: source)
        try #require(initial == [.ready(two)])
        let lease = try await service.lease(two)
        await service.release(lease.id)
        let caption = p.appendingPathComponent("晴空物语.srt")
        try Self.srt.write(to: caption)
        for name in ["caption.srt", "media.mkv"] {
            let extra = lease.mediaURL.deletingLastPathComponent().appendingPathComponent(name)
            try Self.srt.write(to: extra)
            let replacement = try await service.retainNext(titleKey: "g5", after: 1, ordered: rows, source: source,
                                                           selectedLocalCaptions: [2: caption])
            #expect(replacement == [.skipped(2, .storeUnavailable)])
            let eviction = try await service.retainNext(titleKey: "g5", after: 2, ordered: rows, source: source)
            #expect(eviction == [.skipped(3, .quota)])
            #expect(await Self.captureError { try await service.remove(two) } == .storeUnavailable)
            #expect(try Data(contentsOf: extra) == Self.srt)
            #expect(try Data(contentsOf: lease.mediaURL) == Self.movie)
            #expect(await service.inventory().first?.isPlayable == true)
            try FileManager.default.removeItem(at: extra)
        }
        try await service.remove(two)
        #expect(await service.inventory().isEmpty)
    }

    @Test func extraRecognisedFilesPreventOrphanCleanup() throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let disk = try OfflineEpisodeDisk(parent: p)
        for names in [["media.mp4", "media.mkv"], ["caption.srt", "caption.vtt"]] {
            let dir = try disk.start(UUID())
            for name in names { try Self.srt.write(to: dir.appendingPathComponent(name)) }
            disk.cleanup(dir)
            for name in names { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == Self.srt) }
        }
    }

    @Test func gapGInventoryAndSpaceIncludeOptInLabelAndCaptionAcrossReopen() async throws {
        let p = try Self.parent()
        defer { try? FileManager.default.removeItem(at: p) }
        let root = URL(string: "https://g5.invalid/a")!
        let version = try OfflineFileVersion(bytes: Self.movie.count, strongETag: Self.tag, sha256: Self.hash)
        let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: root, permission: .clearPersonalFileExport,
                                                  version: { _ in version }, authorization: { _ in nil }, configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [EpisodeFixture.self]
            return configuration
        })
        let limits = OfflineEpisodeLimits(quotaBytes: 1_048_576, minimumFreeBytes: 0)
        let caption = p.appendingPathComponent("晴空物语.srt")
        try Self.srt.write(to: caption)
        let bytes = Self.movie.count + Self.srt.count
        do {
            let service = try OfflineEpisodeService(cacheParent: p, limits: limits)
            try await service.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: "g5",
                                        source: source, displayTitle: "晴空物语")
            let outcomes = try await service.retainNext(titleKey: "g5", after: 1,
                                                         ordered: [Self.row(1, root), Self.row(2, root)],
                                                         source: source, selectedLocalCaptions: [2: caption])
            let identity = try Self.identity(2, source)
            #expect(outcomes == [.ready(identity)])
            try await service.setPinned(true, identity: identity)
            try await service.setPolicy(.init(), for: "g5", source: source)
            let current = await service.summary()
            #expect(current.usedBytes == bytes && current.pinnedBytes == bytes && current.episodeCount == 1)
            #expect(current.quotaBytes == limits.quotaBytes && current.minimumFreeBytes == 0)
            #expect(current.volumeFreeBytes != nil && current.activeJobID == nil)
        }
        let reopened = try OfflineEpisodeService(cacheParent: p, limits: limits)
        let rows = await reopened.inventory()
        #expect(rows.count == 1 && rows.first?.displayTitle == "晴空物语")
        #expect(rows.first?.isPlayable == true && rows.first?.isPinned == true && rows.first?.bytes == bytes)
        #expect(await reopened.prefetchSeries().isEmpty)
    }
}
