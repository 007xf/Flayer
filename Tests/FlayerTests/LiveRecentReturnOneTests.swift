import AVFoundation
import Foundation
import Testing
@testable import Flayer

@MainActor @Suite(.serialized, OfflineDiskIsolation())
struct LiveRecentReturnOneTests {
    private typealias Fixture = LiveRecentRoomTests

    private static func readPicture(_ c: PlaybackCoordinator, page: URL) throws -> Data? {
        // The original player and its connection are still alive. Only this independent reader closes.
        let reopened = MediaLibrary(databaseURL: c.library.databaseURL)
        defer { reopened.close() }
        guard let path = reopened.item(for: page)?.thumbnailPath else { return nil }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    private actor Calls {
        private(set) var count = 0
        func record() { count += 1 }
    }

    @Test(.timeLimit(.minutes(1))) func acceptedFrameIsDurableBeforeAnyDeparture() async throws {
        let dir = try AudioTestSupport.makeFolder("room-durable-frame")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page()
        defer { c.library.close() }
        let media = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("fixture.mkv"), size: "240x360")
        let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        c.liveLastFrame = { _, _ in nil }
        let calls = Calls()
        c.livePictureEncode = { frame in await calls.record(); return await LiveRoomPicture.encodeFrame(frame) }
        defer { signal.finish() }
        do {
            try await Fixture.open(c, page: page, file: media, title: "时轨之门", streamer: "晴空物语") // l10n-ignore
            var observed = frames.makeAsyncIterator()
            try #require(await observed.next() == page)
            await c.lastLivePictureTask?.value
            #expect(c.originalSource?.url == page && c.model.phase == .paused)
            let jpeg = try Self.readPicture(c, page: page)
            #expect(jpeg?.prefix(3) == Data([255,216,255]))
            #expect(jpeg.flatMap(DriveFrameEncoder.dimensions(of:))?.height == 360)
            let path = try #require(c.library.item(for: page)?.thumbnailPath)
            let old = Date(timeIntervalSince1970: 100)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
            c.close(); await c.lastLivePictureTask?.value
            #expect(await calls.count == 1)
            #expect(try Self.readPicture(c, page: page) == jpeg)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == old)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    private static func audio(_ dir: URL) throws -> URL {
        let media = dir.appendingPathComponent("fixture.wav")
        try Data(SurroundFixtures.wav(channels: 1, rate: 8000, data: [UInt8](repeating: 0, count: 320000))).write(to: media)
        return media
    }

    /// The native playback clock leaves the 12 s artwork window without a picture.
    private static func expireWindow(_ c: PlaybackCoordinator) async throws {
        let core = try #require(c.mpv)
        let snapshots = await core.snapshots()
        try await core.seek(to: 14)
        for await snapshot in snapshots where snapshot.position >= 13 && snapshot.state == .paused {
            c.applyMPV(snapshot)
            return
        }
        Issue.record("missing native seek receipt after the capture window")
    }

    @Test(.timeLimit(.minutes(1))) func expiredWindowCoverIsDurableBeforeAnyDeparture() async throws {
        let dir = try AudioTestSupport.makeFolder("room-durable-cover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page(), media = try Self.audio(dir)
        defer { c.library.close() }
        let cover = try #require(URL(string: "https://posters.example.org/room.jpg"))
        let bytes = ArtworkTestSupport.jpeg(width: 100, height: 210)
        let calls = Calls()
        c.liveCoverFetch = { _ in await calls.record(); return bytes }
        c.liveLastFrame = { _, _ in nil }
        do {
            try await Fixture.open(c, page: page, file: media, title: "星环战记", streamer: nil, cover: cover) // l10n-ignore
            try await Self.expireWindow(c)
            await c.lastLivePictureTask?.value
            #expect(c.originalSource?.url == page && c.model.phase == .paused)
            let jpeg = try Self.readPicture(c, page: page)
            #expect(jpeg?.prefix(3) == Data([255,216,255]))
            #expect(jpeg.flatMap(DriveFrameEncoder.dimensions(of:))?.height == 210)
            let path = try #require(c.library.item(for: page)?.thumbnailPath)
            let old = Date(timeIntervalSince1970: 100)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
            if let core = c.mpv { c.applyMPV(await core.playbackSnapshot()) }
            c.close(); await c.lastLivePictureTask?.value
            #expect(await calls.count == 1)
            #expect(try Self.readPicture(c, page: page) == jpeg)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == old)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func expiredInvalidCoverIsNotFetchedAgainOnDeparture() async throws {
        let dir = try AudioTestSupport.makeFolder("room-no-retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page(), media = try Self.audio(dir)
        defer { c.library.close() }
        let cover = try #require(URL(string: "https://posters.example.org/invalid.jpg")), calls = Calls()
        c.liveCoverFetch = { _ in await calls.record(); return Data("<html>not an image</html>".utf8) }
        c.liveLastFrame = { _, _ in nil }
        do {
            try await Fixture.open(c, page: page, file: media, title: "星环战记", streamer: nil, cover: cover) // l10n-ignore
            try await Self.expireWindow(c); await c.lastLivePictureTask?.value
            #expect(await calls.count == 1)
            #expect(try Self.readPicture(c, page: page) == nil)
            c.close(); await c.lastLivePictureTask?.value
            #expect(await calls.count == 1)
            #expect(try Self.readPicture(c, page: page) == nil)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(arguments: [true, false])
    func acceptedPictureDetachesOnlyItsOwnAVOutput(_ keepWholeFrame: Bool) async throws {
        let capture = PlaybackArtworkCapture(), item = AVPlayerItem(asset: AVMutableComposition())
        let unrelated = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(unrelated)
        defer { capture.reset(); item.remove(unrelated) }
        let url = try #require(URL(string: "https://example.invalid/watch"))
        let frame = try #require(RGBFrame(width: 8, height: 8, pixels: (0..<64).flatMap {
            Array(repeating: $0 % 2 == 0 ? UInt8(68) : UInt8(168), count: 3)
        }))
        var accepted = false
        let offer: @MainActor (URL, RGBFrame, Int) -> Void = { _, _, _ in accepted = true }
        capture.begin(url: url, storeGeneration: 1, start: 0, keepWholeFrame: keepWholeFrame)
        // Attach the real AVPlayerItemVideoOutput, then supply deterministic pixels through
        // the existing read closure; no real AV decoder/window is required in this test.
        #expect(capture.observe(position: 0, playerItem: item, readMPV: { _ in frame }, offer: offer) == nil)
        #expect(item.outputs.count == 2 && item.outputs.contains { $0 === unrelated })
        let work = try #require(capture.observe(position: 0, playerItem: nil, readMPV: { _ in frame }, offer: offer))
        await work.value
        #expect(accepted)
        #expect(item.outputs.count == 1 && item.outputs.first === unrelated)
        #expect(capture.observe(position: 2, playerItem: item, readMPV: { _ in frame }, offer: offer) == nil)
        #expect(item.outputs.count == 1)
    }

    @Test(arguments: [true, false])
    func emptyWindowDetachesOnlyItsOwnAVOutput(_ keepWholeFrame: Bool) throws {
        let capture = PlaybackArtworkCapture(), item = AVPlayerItem(asset: AVMutableComposition())
        let unrelated = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(unrelated)
        defer { capture.reset(); item.remove(unrelated) }
        capture.begin(url: try #require(URL(string: "https://example.invalid/watch")), storeGeneration: 1, start: 0, keepWholeFrame: keepWholeFrame)
        let offer: @MainActor (URL, RGBFrame, Int) -> Void = { _, _, _ in Issue.record("empty window accepted a frame") }
        #expect(capture.observe(position: 0, playerItem: item, readMPV: { _ in nil }, offer: offer) == nil)
        #expect(item.outputs.count == 2)
        #expect(capture.observe(position: 13, playerItem: item, readMPV: { _ in nil }, offer: offer) == nil)
        #expect(item.outputs.count == 1 && item.outputs.first === unrelated)
    }

    /// Deliberately ignores cancellation so the tests release stale encoder/cover results at a known point.
    private actor Held {
        private var entered = false, done = false, released = false
        private var ready: CheckedContinuation<Void, Never>?, waiting: CheckedContinuation<Void, Never>?
        func enter() async {
            entered = true; ready?.resume(); ready = nil
            if !released { await withCheckedContinuation { waiting = $0 } }
        }
        func didEnter() async -> Bool {
            if !entered && !done { await withCheckedContinuation { ready = $0 } }
            return entered
        }
        func producerFinished() { done = true; ready?.resume(); ready = nil }
        func release() { released = true; waiting?.resume(); waiting = nil }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["all","addresses","recent","delete","off"], [false,true])
    func privacyWinsBeforeOrAfterInitialFrameWrite(_ action: String, _ afterWrite: Bool) async throws {
        try await privacyCase(action, afterWrite, source: "frame")
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["all","addresses","recent","delete","off"], [false,true])
    func privacyWinsBeforeOrAfterInitialCoverWrite(_ action: String, _ afterWrite: Bool) async throws {
        try await privacyCase(action, afterWrite, source: "cover")
    }

    private func privacyCase(_ action: String, _ afterWrite: Bool, source: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-return-privacy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page()
        defer { c.library.close() }
        let media = source == "frame" ? try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("fixture.mkv"), size: "240x360") : try Self.audio(dir)
        let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let gate = Held(), cover = try #require(URL(string: "https://posters.example.org/privacy.jpg"))
        let bytes = ArtworkTestSupport.jpeg(width: 100, height: 210)
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        defer { signal.finish() }
        c.liveLastFrame = { _, _ in nil }
        c.livePictureEncode = { frame in await gate.enter(); return await LiveRoomPicture.encodeFrame(frame) }
        c.liveCoverFetch = { _ in
            if source == "cover" { await gate.enter(); return bytes }
            Issue.record("unexpected fetch for accepted frame"); return Data()
        }
        do {
            try await Fixture.open(c, page: page, file: media, title: "时轨之门", streamer: "晴空物语", cover: cover) // l10n-ignore
            if source == "frame" {
                var observed = frames.makeAsyncIterator(); try #require(await observed.next() == page)
            } else { try await Self.expireWindow(c) }
            let initial = try #require(c.lastLivePictureTask)
            Task { await initial.value; await gate.producerFinished() }
            try #require(await gate.didEnter())
            #expect(try c.library.toggleFavoritePersisted(url: page))
            let id = try #require(c.library.item(for: page)?.id)
            if afterWrite {
                await gate.release(); await initial.value
                let before = try #require(try Self.readPicture(c, page: page))
                #expect(before.prefix(3) == Data([255,216,255]))
            } else {
                #expect(try Self.readPicture(c, page: page) == nil)
            }
            switch action {
            case "all": _ = c.library.clearHistory()
            case "addresses": c.library.clearURLHistory()
            case "recent": c.library.removeFromRecent(mediaIDs: [id])
            case "delete": c.library.deleteItem(url: page)
            default: c.configuration.persistHistory = false; c.configuration.persistHistory = true
            }
            await gate.release(); await initial.value
            #expect(c.originalSource?.url == page)
            #expect(try Self.readPicture(c, page: page) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: c.library.thumbnailsDirectory.path).isEmpty)
            c.close(); await c.lastLivePictureTask?.value
            if action == "delete" { #expect(c.library.item(for: page) == nil) }
            else {
                let row = try #require(c.library.item(for: page))
                #expect(row.thumbnailPath == nil)
                #expect(c.library.favoriteItems.contains { $0.id == id })
                if action == "off" { #expect(row.title == "时轨之门" && row.artist == "晴空物语") } // l10n-ignore
                else { #expect(row.title == "6" && row.artist.isEmpty) }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: c.library.thumbnailsDirectory.path).isEmpty)
        } catch {
            await gate.release(); await c.shutdown(); await c.lastLivePictureTask?.value
            throw error
        }
        await c.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["frame","cover"])
    func delayedInitialPictureCannotOverwriteAUsableLeavingFrame(_ source: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-late-wins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page()
        defer { c.library.close() }
        let gate = Held(), cover = try #require(URL(string: "https://posters.example.org/late.jpg"))
        let bytes = ArtworkTestSupport.jpeg(width: 100, height: 210)
        let pixels = (0..<(192 * 96 * 3)).map { UInt8(truncatingIfNeeded: $0 * 37) }
        let wide = try #require(RGBFrame(width: 192, height: 96, pixels: pixels))
        let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        defer { signal.finish() }
        c.livePictureEncode = { frame in
            if frame.height > frame.width { await gate.enter() }
            return await LiveRoomPicture.encodeFrame(frame)
        }
        c.liveCoverFetch = { _ in
            if source == "cover" { await gate.enter(); return bytes }
            Issue.record("unexpected cover for accepted frame"); return Data()
        }
        c.liveLastFrame = { _, _ in wide }
        do {
            let media = source == "frame" ? try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("fixture.mkv"), size: "240x360") : try Self.audio(dir)
            try await Fixture.open(c, page: page, file: media, title: "时轨之门", streamer: nil, cover: cover) // l10n-ignore
            if source == "frame" {
                var observed = frames.makeAsyncIterator(); try #require(await observed.next() == page)
            } else { try await Self.expireWindow(c) }
            let initial = try #require(c.lastLivePictureTask)
            Task { await initial.value; await gate.producerFinished() }
            try #require(await gate.didEnter())
            c.close()
            let departure = try #require(c.lastLivePictureTask)
            await departure.value
            let jpeg = try #require(try Self.readPicture(c, page: page))
            #expect(DriveFrameEncoder.dimensions(of: jpeg)?.width == 192)
            await gate.release(); await initial.value
            #expect(try Self.readPicture(c, page: page) == jpeg)
        } catch {
            await gate.release(); await c.shutdown(); await c.lastLivePictureTask?.value
            throw error
        }
        await c.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func optOutDoesNotRetireAnEarlierVisitsPicture() async throws {
        let dir = try AudioTestSupport.makeFolder("room-older-picture")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page()
        defer { c.library.close() }
        let media = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("fixture.mkv"), size: "240x360")
        let gate = Held(), (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        defer { signal.finish() }
        c.liveLastFrame = { _, _ in nil }
        var observed = frames.makeAsyncIterator()
        do {
            try await Fixture.open(c, page: page, file: media, title: "晴空物语", streamer: nil) // l10n-ignore
            try #require(await observed.next() == page)
            await c.lastLivePictureTask?.value
            let older = try #require(try Self.readPicture(c, page: page))
            c.livePictureEncode = { frame in await gate.enter(); return await LiveRoomPicture.encodeFrame(frame) }
            try await Fixture.open(c, page: page, file: media, title: "星环战记", streamer: nil) // l10n-ignore
            try #require(await observed.next() == page)
            let initial = try #require(c.lastLivePictureTask)
            Task { await initial.value; await gate.producerFinished() }
            try #require(await gate.didEnter())
            c.configuration.persistHistory = false
            await gate.release(); await initial.value
            #expect(try Self.readPicture(c, page: page) == older)
        } catch { await gate.release(); await c.shutdown(); await c.lastLivePictureTask?.value; throw error }
        await c.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func realSystemEngineAcceptsAndDetachesWithoutLeavingLiveRoom() async throws {
        let dir = try AudioTestSupport.makeFolder("room-system-picture")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), page = try Fixture.page()
        defer { c.library.close() }
        let media = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("fixture.mp4"), seconds: 20, size: "240x360", codec: "libx264")
        let adapter = Fixture.Adapter(page: page, movie: media, title: "时轨之门", streamer: "晴空物语") // l10n-ignore
        c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: .init(store: LiveSessionStore()), capabilities: .init())
        let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        defer { signal.finish() }
        do {
            try await c.open(.init(source: .url(page), autoplay: true, enginePreference: .avfoundation))
            try #require(c.model.engine == .avfoundation)
            let item = try #require(c.avEngine.player.currentItem)
            var observed = frames.makeAsyncIterator()
            try #require(await observed.next() == page)
            await c.lastLivePictureTask?.value
            #expect(c.avEngine.player.currentItem === item && c.originalSource?.url == page)
            #expect(!item.outputs.contains { $0 is AVPlayerItemVideoOutput })
            let bytes = try #require(try Self.readPicture(c, page: page))
            #expect(bytes.prefix(3) == Data([255,216,255]))
            let path = try #require(c.library.item(for: page)?.thumbnailPath), old = Date(timeIntervalSince1970: 100)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
            c.close(); await c.lastLivePictureTask?.value
            #expect(try Self.readPicture(c, page: page) == bytes)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == old)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test func fifthUnusableCandidateExhaustsAndDetachesExactlyOnce() async throws {
        let capture = PlaybackArtworkCapture(), item = AVPlayerItem(asset: AVMutableComposition())
        defer { capture.reset() }
        capture.begin(url: try #require(URL(string: "https://example.invalid/watch")), storeGeneration: 1, start: 0, keepWholeFrame: true)
        let offer: @MainActor (URL, RGBFrame, Int) -> Void = { _, _, _ in Issue.record("empty candidate accepted a frame") }
        var expired = 0
        let onExhausted: @MainActor () -> Void = { expired += 1 }
        #expect(capture.observe(position: 0, playerItem: item, readMPV: { _ in nil }, offer: offer, onExhausted: onExhausted) == nil)
        #expect(item.outputs.count == 1)
        for position in 0...4 {
            let work = try #require(capture.observe(position: Double(position), playerItem: nil, readMPV: { _ in nil }, offer: offer, onExhausted: onExhausted))
            await work.value
        }
        #expect(expired == 1 && item.outputs.isEmpty)
        #expect(capture.observe(position: 13, playerItem: item, readMPV: { _ in nil }, offer: offer, onExhausted: onExhausted) == nil)
        #expect(expired == 1 && item.outputs.isEmpty)
    }
}
