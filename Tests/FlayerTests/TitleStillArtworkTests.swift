import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import Flayer

/// Generated fixtures and an in-process transport. No provider traffic, screenshots or external media.
@MainActor
@Suite("Title still artwork and stored folder candidates")
struct TitleStillArtworkTests {
    private func client(_ wire: FakeArtworkTransport) throws -> TMDBClient {
        let service = OnlineArtworkService.fake(transport: wire, clock: FakeArtworkClock(),
                                                keys: .fake(saved: String(repeating: "a", count: 32)))
        return try #require(service.tmdbClient())
    }

    private func image(_ kind: TMDBDetailImage.Kind = .backdrop) throws -> TMDBDetailImage {
        try #require(TMDBDetailImage(kind: kind, path: "/frame1.jpg"))
    }

    private func tiers(_ wire: FakeArtworkTransport) -> [String] {
        wire.requests.map { $0.url.deletingLastPathComponent().lastPathComponent }
    }

    /// Independent frozen recipe for the opaque, landscape JPEG path of the pre-stills normalizer.
    /// Comparing encoded bytes on the same ImageIO avoids confusing an OS encoder revision with a regression.
    private func oldJPEG(_ data: Data) throws -> Data {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false, kCGImageSourceShouldAllowFloat: false]
        let src = try #require(CGImageSourceCreateWithData(data as CFData, options as CFDictionary))
        let thumb: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 600]
        let frame = try #require(CGImageSourceCreateThumbnailAtIndex(src, 0, thumb as CFDictionary))
        return ArtworkTestSupport.encode(frame, type: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: 0.85])
    }

    @Test func oldDetailTiersKeepURLsKeysDimensionsAndEncodedBytes() async throws {
        let input = ArtworkTestSupport.jpeg(width: 1600, height: 800)
        let baseline = try oldJPEG(input)
        let wire = FakeArtworkTransport()
        wire.update { $0.imageData = input }
        let tmdb = try client(wire)
        let old: [(TMDBDetailImage.Kind, String)] = [(.poster, "w500"), (.profile, "w185"), (.still, "w300"), (.backdrop, "w780")]
        for (kind, tier) in old {
            let ref = try image(kind)
            let url = try #require(ref.url)
            let address = TMDBClient.defaultImageBase + tier + ref.path
            #expect(url.absoluteString == address)
            #expect(LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url) == "online/image/tmdb/" + address)
            let result = try await tmdb.detailImage(ref)
            #expect(result.width == 600 && result.height == 300 && result.fileExtension == "jpg")
            #expect(result.data == baseline)
            if kind != .backdrop { #expect(ref.originalStillURL == nil) }
        }
        #expect(tiers(wire) == ["w500", "w185", "w300", "w780"])
        // The opt-in larger tier must not overwrite the old backdrop key or normalize it to poster size.
        wire.update { $0.imageData = ArtworkTestSupport.flatJPEG(width: 3200, height: 1600) }
        let ref = try image()
        let full = try await tmdb.largeStill(ref, isAllowed: { true })
        let url = try #require(ref.originalStillURL)
        #expect(full.width == 2400 && full.height == 1200)
        #expect(LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url)
                == "online/image/tmdb/" + TMDBClient.defaultImageBase + "original" + ref.path)
        #expect(tiers(wire).last == "original")
    }

    /// A real JPEG with legal comment segments, not a random buffer with a forged JPEG header.
    private func oversizedJPEG() -> Data {
        let base = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        let comment = Data([0xff, 0xfe, 0xff, 0xff]) + Data(repeating: 0, count: 65_533)
        var data = Data(base.prefix(2))
        while data.count <= ArtworkImageNormalizer.maximumInputBytes { data.append(comment) }
        data.append(contentsOf: base.dropFirst(2))
        return data
    }

    @Test func realByteSideAndPixelLimitsEachFallBackExactlyOnce() async throws {
        let ref = try image(), fallback = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        for (kind, expected) in [("bytes", ArtworkImageError.tooLarge), ("side", .dimensionsTooLarge), ("pixels", .dimensionsTooLarge)] {
            let bytes: Data
            switch kind {
            case "bytes": bytes = oversizedJPEG()
            case "side": bytes = ArtworkTestSupport.flatJPEG(width: 20_000, height: 100)
            default: bytes = ArtworkTestSupport.flatJPEG(width: 6500, height: 6500)
            }
            do {
                _ = try ArtworkImageNormalizer.normalize(bytes, boxWidth: 2400, boxHeight: 2400)
                Issue.record("Oversize original was accepted: \(kind)")
            } catch let error as ArtworkImageError {
                print("STILLS-A measured original \(kind): \(error)")
                #expect(error == expected)
            }
            let wire = FakeArtworkTransport()
            wire.update { $0.imageData = bytes }
            wire.onSend = { [weak wire] request in
                if request.url.path.contains("/original/") { wire?.update { $0.imageData = fallback } }
            }
            let result = try await client(wire).largeStill(ref, isAllowed: { true })
            #expect(result.width == 1280 && result.height == 720)
            #expect(tiers(wire) == ["original", "w1280"])
        }
    }

    @Test func networkAndMalformedFailuresNeverInitiateSizeFallbackAndCanRetry() async throws {
        let ref = try image(), good = ArtworkTestSupport.flatJPEG(width: 1280, height: 720)
        for (kind, expected) in [("truncated", ArtworkImageError.truncated), ("text", .notAnImage)] {
            let wire = FakeArtworkTransport()
            wire.update { $0.imageData = kind == "truncated" ? Data(good.dropLast(8)) : Data("not an image".utf8) }
            let tmdb = try client(wire)
            do {
                _ = try await tmdb.largeStill(ref, isAllowed: { true })
                Issue.record("Malformed original was accepted")
            } catch let error as ArtworkImageError { #expect(error == expected) }
            #expect(tiers(wire) == ["original"])
            wire.update { $0.imageData = good }
            let recovered = try await tmdb.largeStill(ref, isAllowed: { true })
            #expect(recovered.width == 1280)
            #expect(tiers(wire) == ["original", "original"])
        }
        let missing = FakeArtworkTransport()
        missing.update { $0.imageStatus = 404 }
        do {
            _ = try await client(missing).largeStill(ref, isAllowed: { true })
            Issue.record("Unexpected success on 404")
        } catch let error as ArtworkOnlineError { #expect(error == .http(404)) }
        #expect(tiers(missing) == ["original"])
        let timedOut = FakeArtworkTransport()
        timedOut.onSend = { _ in throw ArtworkOnlineError.timeout }
        do {
            _ = try await client(timedOut).largeStill(ref, isAllowed: { true })
            Issue.record("Unexpected success on timeout")
        } catch let error as ArtworkOnlineError { #expect(error == .timeout) }
        #expect(!tiers(timedOut).contains("w1280"))
    }

    @Test func transportCapRechecksPermissionAndNeverReportsFallback404AsMissingOriginal() async throws {
        let ref = try image()
        let closed = FakeArtworkTransport()
        closed.onSend = { _ in throw ArtworkOnlineError.tooLarge }
        do {
            _ = try await client(closed).largeStill(ref, isAllowed: { closed.count == 0 })
            Issue.record("Closed gate allowed the fallback")
        } catch let error as ArtworkOnlineError { #expect(error == .disabled) }
        #expect(tiers(closed) == ["original"])
        let smallerMissing = FakeArtworkTransport()
        smallerMissing.update { $0.imageStatus = 404 }
        smallerMissing.onSend = { request in
            if request.url.path.contains("/original/") { throw ArtworkOnlineError.tooLarge }
        }
        do {
            _ = try await client(smallerMissing).largeStill(ref, isAllowed: { true })
            Issue.record("Unexpected success")
        } catch let error as ArtworkOnlineError { #expect(error == .tooLarge) }
        #expect(tiers(smallerMissing) == ["original", "w1280"])
    }

    private func sidecar(_ video: URL) async -> (file: URL, artwork: NormalizedArtwork)? {
        await CatalogArtwork.backdrop(for: video, parsed: MediaTitleParser.parse(url: video))
    }

    @Test func mixedFolderNeverSharesGenericArtAndBadOwnCandidateCannotHideAGoodOne() async throws {
        let dir = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("晴空物语.mkv"), second = dir.appendingPathComponent("雾港的回声.mkv")
        try Data([1]).write(to: first); try Data([2]).write(to: second)
        try ArtworkTestSupport.flatJPEG(width: 1280, height: 720).write(to: dir.appendingPathComponent("fanart.jpg"))
        let mixedFirst = await sidecar(first), mixedSecond = await sidecar(second)
        #expect(mixedFirst == nil && mixedSecond == nil)
        try ArtworkTestSupport.flatJPEG(width: 959, height: 500).write(to: dir.appendingPathComponent("晴空物语-landscape.jpg"))
        try ArtworkTestSupport.flatJPEG(width: 1000, height: 1200).write(to: dir.appendingPathComponent("晴空物语-thumb.jpg"))
        let own = dir.appendingPathComponent("晴空物语-fanart.jpg")
        try ArtworkTestSupport.flatJPEG(width: 1300, height: 1000).write(to: own)
        let found = await sidecar(first), other = await sidecar(second)
        #expect(found?.file.path == own.path && found?.artwork.width == 1300 && found?.artwork.height == 1000)
        #expect(other == nil)
    }

    @Test func verifiedSingleMovieAcceptsGenericOnlyWhenLandscapeAndWideEnough() async throws {
        let dir = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("时轨之门.mkv"), generic = dir.appendingPathComponent("backdrop.jpg")
        try Data([1]).write(to: video)
        try ArtworkTestSupport.flatJPEG(width: 959, height: 500).write(to: generic)
        let tooNarrow = await sidecar(video); #expect(tooNarrow == nil)
        try ArtworkTestSupport.flatJPEG(width: 960, height: 740).write(to: generic)
        let tooTall = await sidecar(video); #expect(tooTall == nil)
        try ArtworkTestSupport.flatJPEG(width: 960, height: 700).write(to: generic)
        let accepted = await sidecar(video); #expect(accepted?.file.path == generic.path && accepted?.artwork.width == 960)
        let other = dir.appendingPathComponent("星环战记.mkv"); try Data([1]).write(to: other)
        let nowMixed = await sidecar(video); #expect(nowMixed == nil)
    }

    @Test func separateDiskBudgetAndAgeAndBothClearPathsFenceOldWriters() throws {
        let root = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let store = try #require(library.artworkStore)
        let still = store.stillCache, detail = store.detailCache, g = store.currentGeneration
        #expect(still.directory != detail.directory && still.policy.maxBytes == 200 * 1024 * 1024 && still.policy.maxAge == 30 * 86400)
        let saved = try #require(detail.write(Data([1]), key: "a", extension: "jpg", generation: g))
        let old = try #require(still.write(Data([2]), key: "a", extension: "jpg", generation: g))
        let newer = try #require(still.write(Data([3]), key: "b", extension: "jpg", generation: g))
        for file in [old, newer] {
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 101 * 1024 * 1024); try handle.close()
        }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-200)], ofItemAtPath: old.path)
        still.prune(generation: g)
        #expect(!FileManager.default.fileExists(atPath: old.path) && FileManager.default.fileExists(atPath: newer.path))
        #expect(try Data(contentsOf: saved) == Data([1]))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-31 * 86400)], ofItemAtPath: newer.path)
        still.prune(generation: g)
        #expect(!FileManager.default.fileExists(atPath: newer.path))
        let beforeClear = try #require(still.write(Data([4]), key: "c", extension: "png", generation: g))
        try store.clearCacheChecked()
        #expect(!FileManager.default.fileExists(atPath: beforeClear.path))
        #expect(still.write(Data([9]), key: "c", extension: "png", generation: g) == nil)
        let h = store.currentGeneration
        let beforeHistory = try #require(still.write(Data([5]), key: "c", extension: "jpg", generation: h))
        _ = library.clearHistory(translationCacheDirectory: root.appendingPathComponent("translation"))
        #expect(!FileManager.default.fileExists(atPath: beforeHistory.path) && store.currentGeneration > h)
        #expect(still.write(Data([9]), key: "c", extension: "jpg", generation: h) == nil)
    }

    @Test func folderCandidatesUseStoredDatesExactFolderBoundsAndStrictLimit() throws {
        let base = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let library = MediaLibrary(databaseURL: base.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let db = try #require(library.database)
        let cinema = try CinemaStore(database: db)
        let source = try cinema.upsertSource(CinemaSource(id: "source-a", kind: .localFolder, name: "时轨之门", path: base.path))
        let folderName = "a%_b"
        let folder = base.appendingPathComponent(folderName, isDirectory: true)
        var entries: [CinemaEntry] = []
        for index in 0..<67 {
            let prefix = index == 65 ? "aZZb" : index == 66 ? "a%_b2" : folderName
            let relative = "\(prefix)/nested/晴空物语.\(index).mkv"
            let added = Double(100 + index)
            try db.run("INSERT INTO media(path,title,date_added) VALUES(?,?,?)",
                       [.text(base.appendingPathComponent(relative).path), .text("晴空物语"), .real(added)])
            entries.append(CinemaEntry(id: "r\(index)", sourceID: source.id, relativePath: relative, title: "晴空物语",
                                       addedAt: Date(timeIntervalSince1970: added)))
        }
        try cinema.commit(CinemaScanResult(entries: entries, missedPaths: []), for: source)
        try cinema.exclude(entryID: "r64")
        let media = library.newestStillItems(in: folder, limit: 100)
        #expect(media.count == 60 && media.first?.url.lastPathComponent == "晴空物语.64.mkv" && media.last?.url.lastPathComponent == "晴空物语.5.mkv")
        let curated = try cinema.newestStillEntries(in: folder, limit: 100)
        #expect(curated.count == 60 && curated.first?.id == "r63" && curated.last?.id == "r4")
        #expect(library.newestStillItems(in: folder, limit: 0).isEmpty)
        #expect(try cinema.newestStillEntries(in: folder, limit: 0).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}

extension TitleStillArtworkTests {
    private actor Deadlines {
        var count = 0
        var open = false
        var sleepers: [CheckedContinuation<Void, Never>] = []
        var observers: [(Int, CheckedContinuation<Void, Never>)] = []

        func wait() async {
            count += 1
            let ready = observers.filter { $0.0 <= count }
            observers.removeAll { $0.0 <= count }
            ready.forEach { $0.1.resume() }
            guard !open else { return }
            await withCheckedContinuation { sleepers.append($0) }
        }
        func registered(_ n: Int) async {
            if count < n { await withCheckedContinuation { observers.append((n, $0)) } }
        }
        func expire() {
            open = true
            let held = sleepers
            sleepers.removeAll()
            held.forEach { $0.resume() }
        }
    }

    @Test func blockedVolumeKeepsItsTwoSlotsAfterTimeoutAndCancellationWhileOtherVolumesWork() async throws {
        let root = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let dead = root.appendingPathComponent("dead", isDirectory: true)
        let live = root.appendingPathComponent("live", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        let good = live.appendingPathComponent("雾港的回声.mkv")
        try Data([1]).write(to: good)
        let image = live.appendingPathComponent("雾港的回声-fanart.jpg")
        try ArtworkTestSupport.flatJPEG(width: 1280, height: 720).write(to: image)
        let timer = Deadlines()
        let pool = StillLocalIOPool(mounts: {
            [.init(mountPoint: dead, fileSystemType: "smbfs", mountSource: "dead"),
             .init(mountPoint: live, fileSystemType: "apfs", mountSource: "live")]
        }, sleep: { _ in await timer.wait() })

        let (starts, started) = AsyncStream<Int>.makeStream()
        let (finishes, finished) = AsyncStream<Int>.makeStream()
        let blocked = DispatchSemaphore(value: 0)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let read: @Sendable (URL, ParsedMediaTitle) -> CatalogArtwork.BackdropResult = { url, parsed in
            if url.deletingLastPathComponent().path == dead.path {
                let number = reads.withLock { $0 += 1; return $0 }
                started.yield(number)
                // An uninterruptible filesystem syscall: the caller may be cancelled but the
                // thread remains held. Should a third be erroneously dispatched, leave an observable result.
                if number <= 2 { blocked.wait() }
                finished.yield(number)
                return .absent
            }
            return CatalogArtwork.readBackdrop(url, parsed)
        }
        let unexpectedRelease = OSAllocatedUnfairLock(initialState: false)
        defer {
            if !unexpectedRelease.withLock({ $0 }) {
                blocked.signal()
                blocked.signal()
            }
            started.finish()
            finished.finish()
            Task { await timer.expire() }
        }
        @Sendable func ask(_ url: URL) async -> CatalogArtwork.BackdropResult {
            await CatalogArtwork.backdropResult(for: url, parsed: MediaTitleParser.parse(url: url), pool: pool, read: read)
        }
        let a = Task { await ask(dead.appendingPathComponent("时轨之门.mkv")) }
        let b = Task { await ask(dead.appendingPathComponent("星环战记.mkv")) }
        var entering = starts.makeAsyncIterator()
        let first = await entering.next(), second = await entering.next()
        #expect(Set([first, second].compactMap { $0 }) == Set([1, 2]))

        let healthy = await ask(good)
        if case .found(let file, let artwork, _) = healthy {
            #expect(file.path == image.path && artwork.width == 1280)
        } else { Issue.record("A held share starved the other volume") }
        // a must end immediately even though both blocking reads continue to hold their volume slots.
        a.cancel()
        if case .unavailable = await a.value {} else { Issue.record("Cancelled file read certified an absence") }
        let c = Task { await ask(dead.appendingPathComponent("晴空物语.mkv")) }
        await timer.registered(4)
        await timer.expire()        // deterministic deadline, no real wait/sleep
        if case .unavailable = await b.value {} else { Issue.record("Timed-out filesystem certified an absence") }
        if case .unavailable = await c.value {} else { Issue.record("Third file read escaped the two-slot bound") }
        #expect(reads.withLock { $0 } == 2)
        // The cancelled/timed-out caller has returned, but the actual readers are still held here.
        // Only releasing the file double lets the real worker return.
        blocked.signal()
        blocked.signal()
        unexpectedRelease.withLock { $0 = true }
        var leaving = finishes.makeAsyncIterator()
        let stopped1 = await leaving.next(), stopped2 = await leaving.next()
        #expect(Set([stopped1, stopped2].compactMap { $0 }) == Set([1, 2]))
    }

    @Test func sidecarInspectionDistinguishesUnreachableAndRevalidatesFileAndOwnership() async throws {
        let root = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("星环战记.mkv")
        func inspect() async -> CatalogArtwork.BackdropResult {
            await CatalogArtwork.backdropResult(for: video, parsed: MediaTitleParser.parse(url: video))
        }
        if case .unavailable = await inspect() {} else { Issue.record("Unreachable movie treated as no sidecar") }
        try Data([1]).write(to: video)
        if case .absent = await inspect() {} else { Issue.record("Verified empty folder not recognized") }
        let art = root.appendingPathComponent("fanart.jpg")
        try ArtworkTestSupport.flatJPEG(width: 1280, height: 720).write(to: art)
        guard case .found(let file, let original, let oldStamp) = await inspect() else {
            Issue.record("Missing eligible sidecar"); return
        }
        #expect(file.path == art.path && original.width == 1280)
        // Replacing the file changes its actual identity, including its content/stamp.
        try ArtworkTestSupport.flatJPEG(width: 960, height: 720).write(to: art, options: .atomic)
        guard case .found(_, let changed, let newStamp) = await inspect() else {
            Issue.record("Changed eligible sidecar not discovered"); return
        }
        #expect(changed.width == 960 && newStamp != oldStamp)
        try Data([1]).write(to: root.appendingPathComponent("晴空物语.mkv"))
        if case .absent = await inspect() {} else { Issue.record("Mixed folder retained generic art") }
    }

    private struct MountedVolumes: CinemaVolumeProbing {
        let values = OSAllocatedUnfairLock(initialState: [CinemaVolume]())
        func mountedVolumes() -> [CinemaVolume] { values.withLock { $0 } }
    }

    @Test func newestRemovableCandidatesUseCurrentUUIDAndNeverTrustOldMountAliases() throws {
        let root = try ArtworkTestSupport.scratchFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old", isDirectory: true)
        let current = root.appendingPathComponent("renamed", isDirectory: true)
        let folder = current.appendingPathComponent("films", isDirectory: true)
        let volumes = MountedVolumes()
        let store = try CinemaStore(path: root.appendingPathComponent("library.sqlite").path,
                                    volumeResolver: .init(probe: volumes))
        let owner = try store.upsertSource(.init(id: "usb1", kind: .removableVolume,
            name: "晴空物语", path: "films", volumeUUID: "volume-id", volumeName: "media"))
        var entries: [CinemaEntry] = []
        for i in 0..<64 {
            let relative = "nested/晴空物语.\(i).mkv"
            entries.append(.init(id: "usb-\(i)", sourceID: owner.id, relativePath: relative, title: "晴空物语",
                addedAt: Date(timeIntervalSince1970: Double(i + 100)),
                stableURL: old.appendingPathComponent("films").appendingPathComponent(relative)))
        }
        try store.commit(CinemaScanResult(entries: entries, missedPaths: []), for: owner)
        try store.exclude(entryID: "usb-63")
        volumes.values.withLock { $0 = [.init(uuid: "VOLUME-ID", name: "media", root: current)] }
        let attached = try store.newestStillEntries(in: folder, limit: 100)
        #expect(attached.count == 60 && attached.first?.id == "usb-62" && attached.last?.id == "usb-3")
        #expect(attached.allSatisfy { $0.isAvailable && ($0.stableURL?.path.hasPrefix(folder.path + "/") == true) })
        #expect(try store.newestStillEntries(in: old.appendingPathComponent("films")).isEmpty)
        #expect(try store.newestStillEntries(in: folder.appendingPathComponent("not-nested")).isEmpty)
        // A different disk at the old mount or ambiguous UUID must not resurrect its aliases.
        volumes.values.withLock { $0 = [.init(uuid: "different-volume", name: "media", root: old)] }
        #expect(try store.newestStillEntries(in: folder).isEmpty)
        #expect(try store.newestStillEntries(in: old.appendingPathComponent("films")).isEmpty)
        volumes.values.withLock {
            $0 = [.init(uuid: "VOLUME-ID", name: "media", root: old),
                  .init(uuid: "volume-id", name: "media", root: current)]
        }
        #expect(try store.newestStillEntries(in: folder).isEmpty)
        volumes.values.withLock { $0 = [] }
        #expect(try store.newestStillEntries(in: folder).isEmpty)
    }
}
