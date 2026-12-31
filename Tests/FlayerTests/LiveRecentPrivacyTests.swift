import Foundation
import Testing
@testable import Flayer

@MainActor @Suite(.serialized, OfflineDiskIsolation())
struct LiveRecentPrivacyTests {
    private typealias Fixture = LiveRecentRoomTests

    private static func wav(_ dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("fixture.wav")
        try Data(SurroundFixtures.wav(channels: 1, rate: 8000, data: [UInt8](repeating: 0, count: 64000))).write(to: url)
        return url
    }

    /// The producer ignores cancellation on purpose: a stale reply really arrives after the test releases it.
    private actor Gate {
        private var entered = false, released = false, finished = false
        private var start: CheckedContinuation<Void, Never>?, finish: CheckedContinuation<Void, Never>?
        func park() async {
            entered = true; start?.resume(); start = nil
            if !released { await withCheckedContinuation { finish = $0 } }
        }
        func producerFinished() {
            finished = true; start?.resume(); start = nil
        }
        func didEnter() async -> Bool {
            if !entered && !finished { await withCheckedContinuation { start = $0 } }
            return entered
        }
        func release() {
            released = true; finish?.resume(); finish = nil
        }
    }

    @Test func fallbackUsesTheStoredShortURLAndDoesNotReplaceSomeoneKnown() async throws {
        let dir = try AudioTestSupport.makeFolder("room-title")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        do {
            try await Fixture.open(c, page: page, file: file, title: "600000", streamer: "  ", fallback: true)
            let first = try #require(c.library.item(for: page))
            #expect(first.title == "6" && first.artist.isEmpty)
            try await Fixture.open(c, page: page, file: file, title: "雾港的回声", streamer: "晴空物语") // l10n-ignore
            try await Fixture.open(c, page: page, file: file, title: "600000", streamer: nil, fallback: true)
            let after = try #require(c.library.item(for: page))
            #expect(after.title == "雾港的回声" && after.artist == "晴空物语") // l10n-ignore
            c.library.search("雾港的回声") // l10n-ignore
            #expect(c.library.items.contains { $0.id == first.id })
            let events = c.library.historyEntries(limit: 3)
            #expect(events.first?.title == after.title && c.library.history.first?.title == after.title)
            #expect(events.last?.title == "6") // the oldest event retains its room number
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test func historyOffAtStartAndToggledDuringPlayCannotCreateOrRestorePicture() async throws {
        let dir = try AudioTestSupport.makeFolder("room-off")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        c.configuration.persistHistory = false
        do {
            try await Fixture.open(c, page: page, file: file, title: "时轨之门", streamer: "星环战记") // l10n-ignore
            c.close()
            #expect(c.library.item(for: page) == nil)
            c.configuration.persistHistory = true
            try await Fixture.open(c, page: page, file: file, title: "时轨之门", streamer: nil) // l10n-ignore
            let before = try #require(c.library.item(for: page))
            c.configuration.persistHistory = false
            c.configuration.persistHistory = true
            c.close()
            #expect(c.lastLivePictureTask == nil)
            let after = try #require(c.library.item(for: page))
            #expect(before.title == after.title && after.thumbnailPath == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: c.library.thumbnailsDirectory.path).isEmpty)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(arguments: ["all", "addresses", "recent", "delete", "revisit", "off"])
    func delayedCoverCannotResurrectOrOverwrite(_ action: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        let gate = Gate(), cover = try #require(URL(string: "https://posters.example.com/one.jpg"))
        let data = ArtworkTestSupport.jpeg(width: 120, height: 200, seed: 4)
        c.liveLastFrame = { _, _ in nil }
        c.liveCoverFetch = { _ in await gate.park(); return data }
        do {
            try await Fixture.open(c, page: page, file: file, title: "时轨之门", streamer: "星环战记", cover: cover) // l10n-ignore
            #expect(try c.library.toggleFavoritePersisted(url: page))
            let id = try #require(c.library.item(for: page)?.id)
            c.close()
            let stale = try #require(c.lastLivePictureTask)
            Task { await stale.value; await gate.producerFinished() }
            try #require(await gate.didEnter())
            switch action {
            case "all": _ = c.library.clearHistory()
            case "addresses": c.library.clearURLHistory()
            case "recent": c.library.removeFromRecent(mediaIDs: [id])
            case "delete": c.library.deleteItem(url: page)
            case "revisit":
                let newImage = ArtworkTestSupport.jpeg(width: 210, height: 110, seed: 2)
                c.liveCoverFetch = { _ in newImage }
                try await Fixture.open(c, page: page, file: file, title: "雾港的回声", streamer: nil, cover: cover) // l10n-ignore
                c.close()
                await c.lastLivePictureTask?.value
            default: c.configuration.persistHistory = false; c.configuration.persistHistory = true
            }
            await gate.release()
            await stale.value
            if action == "revisit" {
                let row = try #require(c.library.item(for: page))
                #expect(row.title == "雾港的回声") // l10n-ignore
                let path = try #require(row.thumbnailPath)
                let size = try #require(DriveFrameEncoder.dimensions(of: Data(contentsOf: URL(fileURLWithPath: path))))
                #expect(size.width > size.height)
            } else {
                if action == "delete" { #expect(c.library.item(for: page) == nil) }
                else {
                    let row = try #require(c.library.item(for: page))
                    #expect(row.thumbnailPath == nil)
                    if action != "off" { #expect(row.title == "6" && row.artist.isEmpty) }
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: c.library.thumbnailsDirectory.path).isEmpty)
            }
        } catch { await gate.release(); await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(arguments: ["all","addresses"])
    func clearWhileStillPlayingWinsAtLeave(_ clear: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-playing-clear")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        let cover = try #require(URL(string: "https://cover.example.com/p.jpg"))
        c.liveCoverFetch = { _ in Issue.record("a cleared visit requested its cover"); return Data() }
        do {
            try await Fixture.open(c, page: page, file: file, title: "时轨之门", streamer: "晴空物语", cover: cover) // l10n-ignore
            #expect(try c.library.toggleFavoritePersisted(url: page))
            if clear == "all" { _ = c.library.clearHistory() } else { c.library.clearURLHistory() }
            c.close(); await c.lastLivePictureTask?.value
            let row = try #require(c.library.item(for: page))
            #expect(row.title == "6" && row.artist.isEmpty && row.thumbnailPath == nil)
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }


    @Test(arguments: ["next", "close", "quit"])
    func playbackDoesNotAwaitUnresponsiveLeavingReader(_ reason: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-no-wait")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), media = try Self.wav(dir), a = try Fixture.page(), b = try Fixture.page("huya")
        defer { c.library.close() }
        let reader = Gate(), clock = Gate()
        c.liveLastFrame = { _, _ in await reader.park(); return nil }
        c.liveFrameDeadline = { await clock.park() }
        do {
            try await Fixture.open(c, page: a, file: media, title: "星环战记", streamer: nil) // l10n-ignore
            let start = ContinuousClock.now
            switch reason {
            case "next": try await Fixture.open(c, page: b, file: media, title: "晴空物语", streamer: nil) // l10n-ignore
            case "quit": await c.shutdown()
            default: c.close()
            }
            print("live-recents stalled \(reason) duration=\(start.duration(to: .now))")
            let job = try #require(c.lastLivePictureTask)
            Task { await job.value; await reader.producerFinished() }
            try #require(await reader.didEnter()) // playback already returned; the reader has not resumed.
            await clock.release()
            await job.value                         // even a cancellation-insensitive reader cannot block fallback.
            #expect(c.library.item(for: a)?.thumbnailPath == nil)
            await reader.release()
            c.liveLastFrame = { _, _ in nil }
        } catch { await clock.release(); await reader.release(); await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["ended","failed"])
    func terminalEngineEventPublishesPictureWithoutClosingTheRoom(_ end: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-terminal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        let cover = try #require(URL(string: "https://posters.example.com/terminal"))
        let bytes = ArtworkTestSupport.jpeg(width: 90, height: 120)
        c.liveCoverFetch = { _ in bytes }
        c.liveLastFrame = { _, _ in nil }
        do {
            try await Fixture.open(c, page: page, file: file, title: "星环战记", streamer: nil, cover: cover) // l10n-ignore
            let current = try #require(c.mpv)
            if end == "failed" {
                // Obtain a genuine native failure from malformed local media; do not fabricate an engine state/error.
                let bad = dir.appendingPathComponent("broken.mkv")
                try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7919) }).write(to: bad)
                let probe = try MPVBackend(configuration: .init(audioEnabled: false))
                do {
                    _ = try await probe.load(url: bad, autoplay: false)
                    do {
                        try await probe.waitUntilReady()
                        Issue.record("malformed local media unexpectedly played")
                    } catch MPVBackendError.operation(let detail) {
                        print("live-recents measured native decoder failure: \(detail)")
                    }
                    let failed = await probe.playbackSnapshot()
                    try #require(failed.state == .failed)
                    let currentState = await current.playbackSnapshot()
                    try #require(failed.generation == currentState.generation)
                    c.applyMPV(failed)
                } catch { await probe.close(); throw error }
                await probe.close()
            } else {
                try await current.setProperty("keep-open", string: "no")
                let snapshots = await current.snapshots()
                try await current.play()
                for await snapshot in snapshots where snapshot.state == .ended {
                    c.applyMPV(snapshot)
                    break
                }
            }
            let job = try #require(c.lastLivePictureTask)
            await job.value
            let path = try #require(c.library.item(for: page)?.thumbnailPath)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)).prefix(3) == Data([255,216,255]))
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test func offlineReopenKeepsNameTitleAndOrderWhenPictureIsIntactMissingOrCorrupt() async throws {
        let dir = try AudioTestSupport.makeFolder("room-reopen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), a = try Fixture.page(), b = try Fixture.page("huya")
        let db = c.library.databaseURL, cover = try #require(URL(string: "https://posters.example.com/room.jpg"))
        let bytes = ArtworkTestSupport.jpeg(width: 190, height: 140)
        c.liveLastFrame = { _, _ in nil }; c.liveCoverFetch = { _ in bytes }
        do {
            try await Fixture.open(c, page: a, file: file, title: "时轨之门", streamer: "晴空物语", cover: cover) // l10n-ignore
            c.close(); await c.lastLivePictureTask?.value
            try await Fixture.open(c, page: b, file: file, title: "星环战记", streamer: "雾港的回声", cover: cover) // l10n-ignore
            c.close(); await c.lastLivePictureTask?.value
        } catch { await c.shutdown(); c.library.close(); throw error }
        await c.shutdown(); c.library.close()
        func inspect() throws -> URL {
            let reopened = MediaLibrary(databaseURL: db)
            defer { reopened.close() }
            let rows = reopened.recentItems
            #expect(rows.map(\.url.absoluteString) == [b.absoluteString,a.absoluteString])
            #expect(rows.map(\.title) == ["星环战记","时轨之门"]) // l10n-ignore
            #expect(rows.map(\.artist) == ["雾港的回声","晴空物语"]) // l10n-ignore
            return URL(fileURLWithPath: try #require(rows.first?.thumbnailPath))
        }
        let owned = try inspect()
        #expect(DriveFrameEncoder.dimensions(of: try Data(contentsOf: owned)) != nil)
        try Data([0,1,2]).write(to: owned)
        #expect(try inspect() == owned)
        #expect(DriveFrameEncoder.dimensions(of: try Data(contentsOf: owned)) == nil)
        try FileManager.default.removeItem(at: owned)
        #expect(try inspect() == owned)
        #expect(!FileManager.default.fileExists(atPath: owned.path))
    }

    @Test(arguments: ["all", "addresses"]) func bookmarkSurvivesButOnlyTheRoomLosesItsPresentation(_ method: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-bookmark")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        let cover = try #require(URL(string: "https://posters.example.org/bookmark.jpg"))
        let bytes = ArtworkTestSupport.jpeg(width: 100, height: 180)
        c.liveLastFrame = { _, _ in nil }; c.liveCoverFetch = { _ in bytes }
        do {
            try await Fixture.open(c, page: page, file: file, title: "时轨之门", streamer: "星环战记", cover: cover) // l10n-ignore
            c.close(); await c.lastLivePictureTask?.value
            let path = try #require(c.library.item(for: page)?.thumbnailPath)
            let marker = try #require(c.library.addBookmark(url: page, time: 1, title: "晴空物语")) // l10n-ignore
            // The very same mixed-platform domain has ordinary on-demand videos. Preserve their unrelated catalog metadata.
            let host = try #require(LivePlatformMatcher.cookieDomains["youtube"]?.first)
            let control = try #require(URL(string: "https://\(host)/watch?v=0123456789A"))
            c.library.noteOpened(source: .init(url: control))
            let other = try #require(c.library.addBookmark(url: control, time: 1))
            let sql = try #require(c.library.database), controlID = try #require(other.mediaID)
            try sql.run("UPDATE media SET title=?,artist=? WHERE id=?", [.text("雾港的回声"),.text("晴空物语"),.integer(controlID)]) // l10n-ignore
            if method == "all" { _ = c.library.clearHistory() } else { c.library.clearURLHistory() }
            let row = try #require(c.library.item(for: page))
            #expect(row.id == marker.mediaID && row.title == "6" && row.artist.isEmpty && row.thumbnailPath == nil)
            #expect(c.library.bookmarks(for: page).map(\.id) == [marker.id])
            #expect(!FileManager.default.fileExists(atPath: path))
            let vod = try #require(c.library.item(for: control))
            #expect(vod.title == "雾港的回声" && vod.artist == "晴空物语") // l10n-ignore
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(arguments: ["recent", "delete", "addresses", "all"])
    func userThumbnailReferencesAreNeverDeleteTargets(_ method: String) throws {
        let dir = try AudioTestSupport.makeFolder("room-foreign")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { lib.close() }
        let db = try #require(lib.database), page = try Fixture.page()
        lib.noteOpened(source: MediaSource(url: page))
        let id = try #require(lib.item(for: page)?.id)
        let original = dir.appendingPathComponent("personal.jpg"), bytes = Data([1,2,3])
        try bytes.write(to: original)
        try db.run("UPDATE media SET thumbnail_path=? WHERE id=?", [.text(original.path), .integer(id)])
        switch method {
        case "recent": lib.removeFromRecent(mediaIDs: [id])
        case "addresses": lib.clearURLHistory()
        case "all": _ = lib.clearHistory()
        default: lib.deleteItem(url: page)
        }
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test(arguments: ["bad-address","wrong-bytes","oversize","none","transparent"])
    func coverOnlyAfterUnusableFrameAndOnlyBoundedRealImage(_ state: String) async throws {
        let dir = try AudioTestSupport.makeFolder("room-cover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Fixture.player(dir), file = try Self.wav(dir), page = try Fixture.page()
        defer { c.library.close() }
        let cover = state == "none" ? nil : URL(string: state == "bad-address" ? "http://posters.example.com/p" : "https://posters.example.com/p")
        let flat = try #require(RGBFrame(width: 16, height: 16, pixels: [UInt8](repeating: 0, count: 768)))
        c.liveLastFrame = { _, _ in flat }
        let image = ArtworkTestSupport.png(width: 660, height: 990, alpha: true)
        c.liveCoverFetch = { _ in
            switch state {
            case "wrong-bytes": return Data("<html>not an image</html>".utf8)
            case "oversize": return Data(repeating: 0, count: LiveRoomPicture.maximumDownload + 1)
            case "transparent": return image
            default: Issue.record("untrusted or absent address was fetched"); return Data()
            }
        }
        do {
            try await Fixture.open(c, page: page, file: file, title: "时轨之门", streamer: nil, cover: cover) // l10n-ignore
            c.close(); await c.lastLivePictureTask?.value
            let row = try #require(c.library.item(for: page))
            if state == "transparent" {
                let path = try #require(row.thumbnailPath), jpeg = try Data(contentsOf: URL(fileURLWithPath: path))
                #expect(jpeg.prefix(3) == Data([255,216,255]))
                let size = try #require(DriveFrameEncoder.dimensions(of: jpeg))
                #expect(size.height == 640 && (425...428).contains(size.width))
            } else { #expect(row.thumbnailPath == nil) }
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }
}
