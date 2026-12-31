import AppKit
import Combine
import CryptoKit
import Foundation
import Testing
@testable import Flayer

@MainActor @Suite(.serialized, OfflineDiskIsolation())
struct LiveRecentRoomTests {
    // Domain is the existing platform's identity only. The adapter and media bytes are in-process/local.
    static func page(_ id: String = "bilibili", number: String = "6") throws -> URL {
        let domain = try #require(LivePlatformMatcher.cookieDomains[id]?.first)
        return try #require(URL(string: "https://\(["bilibili","douyin"].contains(id) ? "live." : "")\(domain)/\(number)"))
    }
    struct Adapter: LiveSiteAdapter {
        let platform = FlayerLivePlatformInfo(id: "fixture", displayName: "Fixture", brandColorHex: 0)
        let page: URL
        let movie: URL
        let title: String
        let streamer: String?
        var fallback = false
        var cover: URL?
        func match(_ url: URL) -> FlayerLivePlatformMatch? {
            url == page ? .init(platform: platform, roomID: "6", normalizedURL: url) : nil
        }
        func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
            var room = LiveRoomInfo(platform: platform, roomID: "600000", pageURL: page, title: title, streamer: streamer, status: .live, titleIsFallback: fallback)
            room.coverURL = cover
            return room
        }
        func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
            [.init(id: "local", variantID: "local", label: "fixture", url: movie, transport: .http, lineID: "local")]
        }
    }
    static func player(_ dir: URL) -> PlaybackCoordinator {
        _ = NSApplication.shared
        let defaults = TemporaryDefaults.make()
        var cfg = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false, hardwareDecoding: false, persistHistory: true)
        cfg.similarFiles = .selected
        return PlaybackCoordinator(configuration: cfg,
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")), commandDefaults: defaults)
    }
    static func open(_ c: PlaybackCoordinator, page: URL, file: URL, title: String, streamer: String?, autoplay: Bool = false,
                     fallback: Bool = false, cover: URL? = nil) async throws {
        c.liveResolver = NativeLiveResolver(registry: .init(adapters: [Adapter(page: page, movie: file, title: title, streamer: streamer, fallback: fallback, cover: cover)]),
                                            session: .init(store: LiveSessionStore()), capabilities: .init())
        try await c.open(.init(source: .url(page), autoplay: autoplay, enginePreference: .mpv))
    }
    @Test func realOpenPersistsRoomDetailsAndRefreshes() async throws {
        let dir = try AudioTestSupport.makeFolder("live-recent")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Self.player(dir), page = try Self.page(), wav = dir.appendingPathComponent("fixture.wav")
        defer { c.library.close() }
        try Data(SurroundFixtures.wav(channels: 1, rate: 8000, data: [UInt8](repeating: 0, count: 64000))).write(to: wav)
        do {
            try await Self.open(c, page: page, file: wav, title: "时轨之门", streamer: "晴空物语") // l10n-ignore
            let first = try #require(c.library.item(for: page))
            #expect(first.title == "时轨之门" && first.artist == "晴空物语") // l10n-ignore
            #expect(c.library.recentItems.first?.title == first.title)
            try await Self.open(c, page: page, file: wav, title: "星环战记", streamer: nil) // l10n-ignore
            let next = try #require(c.library.item(for: page))
            #expect(next.id == first.id && next.title == "星环战记" && next.artist == "晴空物语") // l10n-ignore
            let start = ContinuousClock.now; c.close()
            print("live-recents close baseline-or-final duration=\(start.duration(to: .now))")
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func nativePictureIsKeptOnLeavingWithoutWaitingForTheNextOpen() async throws {
        let dir = try AudioTestSupport.makeFolder("room-picture")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Self.player(dir), a = try Self.page(), b = try Self.page("huya")
        defer { c.library.close() }
        let portrait = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("a.mkv"), size: "240x360")
        let landscape = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("b.mkv"), size: "360x240")
        let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(2))
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        defer { signal.finish() }
        var observed = frames.makeAsyncIterator()
        do {
            try await Self.open(c, page: a, file: portrait, title: "时轨之门", streamer: nil) // l10n-ignore
            let coreA = try #require(c.mpv)
            _ = try await coreA.waitForFrame(after: 0)
            try #require(await observed.next() == a) // the actual current visit delivered a usable frame
            let start = ContinuousClock.now
            try await Self.open(c, page: b, file: landscape, title: "星环战记", streamer: nil) // l10n-ignore
            print("live-recents next-open duration=\(start.duration(to: .now))")
            let departedA = try #require(c.lastLivePictureTask)
            let coreB = try #require(c.mpv)
            _ = try await coreB.waitForFrame(after: 0)
            try #require(await observed.next() == b)
            let closing = ContinuousClock.now
            c.close()
            print("live-recents close-video duration=\(closing.duration(to: .now))")
            await departedA.value
            await c.lastLivePictureTask?.value
            await c.shutdown()
            let pathA = try #require(c.library.item(for: a)?.thumbnailPath)
            let pathB = try #require(c.library.item(for: b)?.thumbnailPath)
            #expect(pathA != pathB)
            let first = try #require(DriveFrameEncoder.dimensions(of: Data(contentsOf: URL(fileURLWithPath: pathA))))
            let second = try #require(DriveFrameEncoder.dimensions(of: Data(contentsOf: URL(fileURLWithPath: pathB))))
            #expect(first.width < first.height && second.width > second.height)
            #expect(max(first.width, first.height, second.width, second.height) <= 640)
        } catch { await c.shutdown(); throw error }
    }

    @Test(.timeLimit(.minutes(1))) func leavingFrameBeatsEarlyAndReplacesTheSamePrivateFile() async throws {
        let dir = try AudioTestSupport.makeFolder("room-replace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Self.player(dir), page = try Self.page()
        defer { c.library.close() }
        let movie = try await ArtworkTestSupport.makeVideo(at: dir.appendingPathComponent("portrait.mkv"), size: "240x360")
        let (frames, signal) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(2))
        c.acceptedLiveEarlyFrame = { signal.yield($0) }
        defer { signal.finish() }
        var observed = frames.makeAsyncIterator()
        let flat = try #require(RGBFrame(width: 32, height: 32, pixels: [UInt8](repeating: 0, count: 32 * 32 * 3)))
        let pixels = (0..<(192 * 96 * 3)).map { UInt8(truncatingIfNeeded: $0 * 37) }
        let wide = try #require(RGBFrame(width: 192, height: 96, pixels: pixels))
        let cover = try #require(URL(string: "https://posters.example.org/on-file.jpg"))
        c.liveCoverFetch = { _ in Issue.record("cover requested despite available frame"); return Data() }
        do {
            c.liveLastFrame = { _, _ in flat }
            try await Self.open(c, page: page, file: movie, title: "时轨之门", streamer: nil, cover: cover) // l10n-ignore
            try #require(await observed.next() == page) // valid portrait early frame, unusable leaving frame
            c.close(); await c.lastLivePictureTask?.value
            let first = try #require(c.library.item(for: page)), path = try #require(first.thumbnailPath)
            let file = URL(fileURLWithPath: path), data = try Data(contentsOf: file)
            let portrait = try #require(DriveFrameEncoder.dimensions(of: data))
            #expect(portrait.height > portrait.width)
            let old = Date(timeIntervalSince1970: 100)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)

            c.liveLastFrame = { _, _ in wide }
            try await Self.open(c, page: page, file: movie, title: "600000", streamer: "星环战记", fallback: true, cover: cover) // l10n-ignore
            try #require(await observed.next() == page) // another valid portrait; a usable landscape leaving frame has priority.
            var publishedNewPicture = false
            let receipt = c.library.$recentItems.dropFirst().sink { rows in
                guard rows.contains(where: { $0.id == first.id && $0.thumbnailPath == path }),
                      let touched = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return }
                if touched > old { publishedNewPicture = true }
            }
            defer { receipt.cancel() }
            c.close(); await c.lastLivePictureTask?.value
            let next = try #require(c.library.item(for: page)), nextData = try Data(contentsOf: file)
            #expect(next.id == first.id && next.thumbnailPath == path && next.title == first.title)
            #expect(next.artist == "星环战记" && !next.isAudio) // l10n-ignore
            let landscape = try #require(DriveFrameEncoder.dimensions(of: nextData))
            #expect(nextData != data && landscape.width == 192 && landscape.height == 96)
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            #expect(publishedNewPicture)
            #expect(try FileManager.default.contentsOfDirectory(atPath: c.library.thumbnailsDirectory.path) == [file.lastPathComponent])
        } catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    @Test(arguments: ["all", "addresses", "recent", "delete"])
    func clearsOnlyOwnedPictureAndFavoriteMetadata(_ method: String) throws {
        let dir = try AudioTestSupport.makeFolder("live-clear")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { lib.close() }
        let page = try Self.page(), db = try #require(lib.database)
        lib.noteOpened(source: MediaSource(url: page))
        #expect(try lib.toggleFavoritePersisted(url: page))
        let id = try #require(lib.item(for: page)?.id)
        let hash = SHA256.hash(data: Data(page.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = lib.thumbnailsDirectory.appendingPathComponent(hash + ".jpg"), personal = dir.appendingPathComponent("keep.jpg")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: file); try bytes.write(to: personal)
        try db.run("UPDATE media SET title=?, artist=?, thumbnail_path=? WHERE id=?",
                   [.text("时轨之门"), .text("晴空物语"), .text(file.path), .integer(id)]) // l10n-ignore
        switch method {
        case "all": _ = lib.clearHistory()
        case "addresses": lib.clearURLHistory()
        case "recent": lib.removeFromRecent(mediaIDs: [id])
        default: lib.deleteItem(url: page)
        }
        if method == "delete" { #expect(lib.item(for: page) == nil) }
        else {
            let row = try #require(lib.item(for: page))
            #expect(row.title == "6" && row.artist.isEmpty && row.thumbnailPath == nil)
            #expect(lib.favoriteItems.contains { $0.id == row.id })
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: personal) == bytes)
    }
}
