import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// The live page over the real library: what a visit leaves behind, and what is on screen when it is taken away or replaced.
@MainActor
@Suite("Live rooms from the library", .serialized)
struct LiveRoomLibraryTests {
    private nonisolated static let address = "https://live.bilibili.com/21452505"
    private static let red = CGColor(srgbRed: 0.9, green: 0, blue: 0, alpha: 1), blue = CGColor(srgbRed: 0, green: 0, blue: 0.9, alpha: 1)

    private func withLibrary(_ run: (MediaLibrary) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "live-library"); defer { rig.finish() }
        try await run(rig.library)
    }

    private func withPage(_ run: (FlayerSession, MediaLibrary) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "live-library-page"); defer { rig.finish() }
        let defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: rig.library, commandDefaults: defaults))
        let store = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        store.attach(to: session)
        try await FlayerPreferencesStore.$scopedStore.withValue(store) { try await run(session, rig.library) }
        await session.controller.shutdown()
    }

    /// As the player tells the library of a room it has opened.
    @discardableResult
    private func watch(_ library: MediaLibrary, _ address: String = Self.address, title: String? = nil, streamer: String? = nil) throws -> LiveHistoryVisit {
        let page = try #require(URL(string: address)), platform = try #require(LiveSiteRegistry.standard.detect(page)).platform
        let room = LiveRoomInfo(platform: platform, roomID: "600000", pageURL: page, title: title ?? platform.displayName, streamer: streamer, status: .live, titleIsFallback: title == nil)
        return try #require(library.notePlaybackOpened(source: MediaSource(url: page, kind: .url), resumeSource: nil, liveRoom: room))
    }

    private func jpeg(_ colour: CGColor) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try #require(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(colour)
        canvas.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        let file = FlayerRenderTileArt.write(try #require(canvas.makeImage()), to: FileManager.default.temporaryDirectory.appendingPathComponent("live-library-\(UUID().uuidString).jpg"))
        defer { try? FileManager.default.removeItem(at: file) }
        return try Data(contentsOf: file)
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// The page's model, kept up to date as the page does it.
    private func model(_ library: MediaLibrary, art: RoomTileArt) -> (LiveRoomsModel, AnyObject) {
        let model = LiveRoomsModel(items: library.recentItems, detector: .standard, art: art)
        return (model, library.$recentItems.sink { model.take($0) } as AnyObject)
    }

    private func key(_ room: LiveRoom?) -> RoomTileArt.Key? {
        if case .art(let key)? = room.map({ LiveRoomTileData.make($0).picture }) { return key }
        return nil
    }

    // MARK: What a visit leaves

    @Test func aVisitGivesTheTileItsStreamerTitleAndPictureAndClearingTakesAllThree() async throws {
        for way in ["all", "addresses", "recent", "delete"] {
            try await withLibrary { library in
                let art = RoomTileArt(), (model, following) = model(library, art: art), page = try #require(URL(string: Self.address))
                defer { withExtendedLifetime(following) {} }
                let visit = try watch(library, title: "Finishing the old one", streamer: "Arcade Corner")
                var tile = LiveRoomTileData.make(try #require(model.rooms.first))
                #expect(tile.title == "Arcade Corner" && tile.caption == "Finishing the old one" && tile.picture == .none)
                #expect(library.saveRoomPicture(try jpeg(Self.red), for: visit))
                #expect(await until { key(model.rooms.first) != nil })
                let first = try #require(key(model.rooms.first)), old = try #require(await art.image(first)), row = library.recentItems

                // The next evening's picture: the same file, and nothing else in the row is another.
                #expect(library.saveRoomPicture(try jpeg(Self.blue), for: visit))
                #expect(library.recentItems == row, "the row says the same")
                #expect(await until { key(model.rooms.first) != first })
                let second = try #require(key(model.rooms.first)), new = try #require(await art.image(second))
                #expect(new !== old && art.cached(first) == nil)

                switch way {
                case "all": _ = library.clearHistory()
                case "addresses": library.clearURLHistory()
                case "recent": library.removeFromRecent(mediaIDs: [visit.id])
                default: library.deleteItem(url: page)
                }
                #expect(model.rooms.isEmpty, "\(way)")
                // Watched again, and this time the platform says nothing: nothing of before is left.
                try watch(library)
                tile = LiveRoomTileData.make(try #require(model.rooms.first))
                #expect(tile.title == FL("房间 \("21452505")") && tile.caption == nil && tile.picture == .none && tile.number == nil, "\(way): \(tile)")
            }
        }
    }

    @Test func aRoomWithEverythingOneWithATitleAndOneWithItsNumberStandSideBySide() async throws {
        try await withLibrary { library in
            try watch(library, "https://www.huya.com/660000")
            // No streamer is told by this platform.
            try watch(library, title: "Night Radio")
            try watch(library, "https://www.douyu.com/60937", title: "Finishing the old one", streamer: "Arcade Corner")
            let tiles = LiveRoomsModel(items: library.recentItems, detector: .standard, art: RoomTileArt()).rooms.map { LiveRoomTileData.make($0) }
            #expect(tiles.map(\.title) == ["Arcade Corner", "Night Radio", FL("房间 \("660000")")])
            #expect(tiles.map(\.caption) == ["Finishing the old one", nil, nil])
            #expect(tiles.map(\.number) == ["60937", "21452505", nil])
        }
    }

    /// Whatever the address looks like, the library's own stand-in for a title is recognised.
    @Test(arguments: [
        ("https://live.bilibili.com/21452505?live_from=85001&spm_id_from=333.1007", "21452505"), ("https://live.bilibili.com/21452505/", "21452505"),
        ("https://live.bilibili.com/h5/21452505", "21452505"), ("https://www.huya.com/harbor.cam", "harbor.cam"), ("https://www.huya.com/harbor.cam/?from=share", "harbor.cam"),
        ("https://www.twitch.tv/FixtureRoom", "FixtureRoom"), ("https://www.youtube.com/@harborcam/live", "@harborcam"), ("https://www.youtube.com/channel/UCfixture01/live", "UCfixture01"),
        ("https://www.huya.com/harbor%20cam", "harbor cam"), ("https://www.youtube.com/c/harborcam/live", "harborcam"), ("https://www.youtube.com/user/harborcam/live", "harborcam"),
        ("https://www.nimo.tv/live/660000", "660000"), ("https://www.nimo.tv/660000", "660000"), ("https://www.facebook.com/harborcam/live", "harborcam"),
    ])
    func aRoomWithoutATitleIsNamedByItsNumber(address: String, number: String) async throws {
        try await withLibrary { library in
            try watch(library, address)
            let room = try #require(LiveRoomsModel(items: library.recentItems, detector: .standard, art: RoomTileArt()).rooms.first), tile = LiveRoomTileData.make(room)
            #expect(tile.title == FL("房间 \(number)") && tile.caption == nil, "\(room.item.title): \(tile)")
            try watch(library, address, streamer: "Harbor Cam")
            let named = LiveRoomTileData.make(try #require(LiveRoomsModel(items: library.recentItems, detector: .standard, art: RoomTileArt()).rooms.first))
            #expect(named.title == "Harbor Cam" && named.caption == nil, "\(named)")
        }
    }

    @Test func aTitleThatIsOnlyPartOfTheNameInTheAddressIsATitle() async throws {
        try await withLibrary { library in
            try watch(library, "https://www.huya.com/harbor.cam", title: "Harbor", streamer: "Arcade Corner")
            #expect(LiveRoomTileData.make(try #require(LiveRoomsModel(items: library.recentItems, detector: .standard, art: RoomTileArt()).rooms.first)).caption == "Harbor")
        }
    }

    @Test func aRoomOpenedByTwoAddressesIsOneTile() async throws {
        try await withLibrary { library in
            for address in ["https://www.huya.com/660000", "http://www.huya.com/660000", "https://huya.com/660000/"] { try watch(library, address, title: address.hasSuffix("/") ? "Night Radio" : nil) }
            try watch(library, "https://www.huya.com/660001")
            for name in ["UCfixture01", "UCfixture02"] { try watch(library, "https://www.youtube.com/channel/\(name)/live") }
            #expect(library.recentItems.count == 6, "the library keeps each address")
            let rooms = LiveRoomsModel(items: library.recentItems, detector: .standard, art: RoomTileArt()).rooms
            #expect(rooms.count == 4 && rooms.last?.item.title == "Night Radio", "the last visit is the one shown: \(rooms.map(\.id))")
        }
    }

    /// The same room behind addresses that differ in more than their form, and rooms that only look alike.
    @Test(arguments: [
        (["https://live.bilibili.com/21452505", "https://live.bilibili.com/h5/21452505", "https://live.bilibili.com/blanc/21452505"], 1),
        (["https://www.twitch.tv/FixtureRoom", "https://m.twitch.tv/fixtureroom"], 1),
        (["https://www.douyu.com/60937", "https://m.douyu.com/60937/"], 1),
        (["https://www.twitch.tv/popout/harborcam/chat", "https://www.twitch.tv/popout/arcadecorner/chat"], 2),
        (["https://www.youtube.com/c/harborcam/live", "https://www.youtube.com/c/arcadecorner/live"], 2),
        (["https://www.nimo.tv/live/660000", "https://www.nimo.tv/live/660001"], 2),
    ])
    func aRoomIsKnownByItsNumberWhereThatIsSure(addresses: [String], tiles: Int) async throws {
        try await withLibrary { library in
            for address in addresses { try watch(library, address) }
            #expect(library.recentItems.count == addresses.count, "the library keeps each address")
            let rooms = LiveRoomsModel(items: library.recentItems, detector: .standard, art: RoomTileArt()).rooms
            #expect(rooms.count == tiles && rooms.first?.item.url.absoluteString == addresses.last, "\(rooms.map(\.id))")
        }
    }

    /// What a visit by another address did not tell is taken from the visit before; what it told is not.
    @Test func aBareVisitByAnotherAddressKeepsWhatIsKnownOfTheRoom() async throws {
        try await withLibrary { library in
            let known = try watch(library, "https://www.huya.com/660000", title: "Finishing the old one", streamer: "Arcade Corner")
            #expect(library.saveRoomPicture(try jpeg(Self.red), for: known))
            let path = try #require(library.recentItems.first?.thumbnailPath), art = RoomTileArt()
            let bare = try watch(library, "http://huya.com/660000/")
            let (model, following) = model(library, art: art)
            defer { withExtendedLifetime(following) {} }
            #expect(library.recentItems.count == 2 && model.rooms.count == 1)
            let room = try #require(model.rooms.first), tile = LiveRoomTileData.make(room)
            #expect(room.item.url.absoluteString == "http://huya.com/660000/" && room.item.lastPlayed == library.recentItems.first?.lastPlayed, "the last visit's address and day")
            #expect(tile.title == "Arcade Corner" && tile.caption == "Finishing the old one" && tile.number == "660000", "\(tile)")
            #expect(await until { model.rooms.first.flatMap { key($0) } != nil } && model.rooms.first?.cover.path == path)

            // It has a title and a picture of its own now.
            try watch(library, "http://huya.com/660000/", title: "Night Radio")
            #expect(library.saveRoomPicture(try jpeg(Self.blue), for: bare) == false, "an earlier visit writes nothing")
            let last = try watch(library, "http://huya.com/660000/", title: "Night Radio")
            #expect(library.saveRoomPicture(try jpeg(Self.blue), for: last))
            let own = try #require(library.recentItems.first?.thumbnailPath)
            #expect(own != path && model.rooms.first?.cover.path == own)
            #expect(model.rooms.first.map { LiveRoomTileData.make($0).caption } == "Night Radio" && model.rooms.first?.item.artist == "Arcade Corner")
        }
    }

    // MARK: The streamer comes later

    private struct FirstRoomPicture: View {
        @ObservedObject var model: LiveRoomsModel
        let art: RoomTileArt
        var body: some View {
            if let room = model.rooms.first { RoomTilePicture(wanted: LiveRoomTileData.make(room).picture, seed: "x", art: art) { LiveRoomBlank(platform: "x", number: nil, brandHex: 0x00FF00) } }
        }
    }

    /// As the player does when the platform answers after the room was opened: the name is written to the row, and the list is published again.
    private func nameArrives(_ name: String, in library: MediaLibrary, _ visit: LiveHistoryVisit) throws {
        try #require(library.database).run("UPDATE media SET artist=? WHERE id=?", [.text(name), .integer(visit.id)])
        library.refreshRecent()
    }

    @Test func aStreamerWhoseNameComesLaterTakesTheFirstLineAndThePictureStays() async throws {
        try await withLibrary { library in
            let made = OSAllocatedUnfairLock(initialState: 0), file = try jpeg(Self.red)
            let art = RoomTileArt { _ in
                made.withLock { $0 += 1 }
                return CGImageSourceCreateWithData(file as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            }
            let visit = try watch(library, title: "Night Radio"), (model, following) = model(library, art: art)
            defer { withExtendedLifetime(following) {} }
            #expect(library.saveRoomPicture(file, for: visit))
            let stage = await RoomPageStage(FirstRoomPicture(model: model, art: art), size: CGSize(width: 160, height: 90)); defer { stage.close() }
            @MainActor func shown() throws -> NSColor { try #require(try stage.picture().colorAt(x: 40, y: 40)?.usingColorSpace(.sRGB)) }
            #expect(await stage.until { (try? shown()).map(isRed) == true })
            let before = LiveRoomTileData.make(try #require(model.rooms.first)), picture = try #require(key(model.rooms.first)), image = try #require(art.cached(picture))
            #expect(before.title == "Night Radio" && before.caption == nil && made.withLock { $0 } == 1)

            var wanted: [RoomTileArt.Key?] = []
            let watching = model.$rooms.dropFirst().sink { wanted.append(key($0.first)) }
            defer { watching.cancel() }
            try nameArrives("Harbor Cam", in: library, visit)
            let after = LiveRoomTileData.make(try #require(model.rooms.first))
            #expect(after.title == "Harbor Cam" && after.caption == "Night Radio" && after.number == before.number)
            // The picture is never to go: long enough for one that is made again to show.
            for _ in 0..<30 {
                #expect(isRed(try shown()))
                await stage.settle(1)
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!wanted.isEmpty && wanted.allSatisfy { $0 == picture }, "the same picture is asked for all the time")
            #expect(made.withLock { $0 } == 1 && art.cached(picture) === image)
        }
    }

    @Test func theOpenPageShowsALateNameWithoutAFrameWithoutThePicture() async throws {
        try await withPage { session, library in
            let visit = try watch(library, title: "Night Radio"), size = CGSize(width: 1180, height: 760)
            #expect(library.saveRoomPicture(try jpeg(Self.red), for: visit))
            let path = try #require(library.recentItems.first?.thumbnailPath)
            let stage = await RoomPageStage(LivePage(session: session, height: size.height).environment(\.roomFrame, RoomLayout.frame(windowSize: size, sidebarHidden: true)), size: size)
            defer { stage.close(); RoomTileArt.shared.forgetCovers(of: [path]) }
            @MainActor func shown() throws -> NSColor {
                let tile = try #require(stage.frames["live.room.0"]), picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / size.width
                return try #require(picture.colorAt(x: Int((tile.minX + 24) * scale), y: Int((tile.minY + 24) * scale))?.usingColorSpace(.sRGB))
            }
            #expect(await stage.until { (try? shown()).map(isRed) == true })
            #expect(stage.frames["live.room.name.Night Radio"] != nil && stage.frames["live.room.name.Harbor Cam"] == nil)
            let image = RoomTileArt.shared.latestCover(path: path, width: RoomTileArt.Width.tile), place = stage.frames["live.room.0"]
            try nameArrives("Harbor Cam", in: library, visit)
            // No frame without the picture while the name takes its place.
            for _ in 0..<30 {
                #expect(isRed(try shown()))
                await stage.settle(1)
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(stage.frames["live.room.name.Harbor Cam"] != nil && stage.frames["live.room.0"]?.origin == place?.origin)
            #expect(image != nil && RoomTileArt.shared.latestCover(path: path, width: RoomTileArt.Width.tile) === image, "not made again")
        }
    }

    // MARK: A picture that is gone

    /// The colour in the first frame of the room's tile, before anything has been read.
    private func firstFrame(_ session: FlayerSession) throws -> NSColor {
        let room = try #require(session.makeLiveRooms().rooms.first)
        let made = try #require(ImageRenderer(content: LiveRoomTile(room: room, reservesCaption: false) {}.frame(width: 240).flayerFamilyRoot(.room)).cgImage)
        return try #require(NSBitmapImageRep(cgImage: made).colorAt(x: 40, y: 40)?.usingColorSpace(.sRGB))
    }

    private func isRed(_ colour: NSColor) -> Bool { colour.redComponent > 0.6 && colour.blueComponent < 0.3 }
    private func isBlue(_ colour: NSColor) -> Bool { colour.blueComponent > 0.6 && colour.redComponent < 0.35 }

    /// All of it happens while the page is closed: the keeper of the session has to notice.
    @Test(arguments: ["recent", "addresses", "all", "off", "delete"])
    func aRoomWatchedAgainAfterItsPictureWentNeverShowsTheOldOne(way: String) async throws {
        try await withPage { session, library in
            let page = try #require(URL(string: Self.address)), visit = try watch(library, title: "Night Radio")
            #expect(library.saveRoomPicture(try jpeg(Self.red), for: visit))
            let path = try #require(library.recentItems.first?.thumbnailPath), width = RoomTileArt.Width.tile
            let model = session.makeLiveRooms()
            model.take(library.recentItems)
            #expect(await until { key(model.rooms.first) != nil })
            _ = await RoomTileArt.shared.image(try #require(key(model.rooms.first)))
            #expect(isRed(try firstFrame(session)), "a picture in memory is there at once")

            // Replaced: the old one stays until the new one is made.
            #expect(library.saveRoomPicture(try jpeg(Self.red), for: visit))
            #expect(isRed(try firstFrame(session)))

            switch way {
            case "recent": library.removeFromRecent(mediaIDs: [visit.id])
            case "addresses": library.clearURLHistory()
            case "all": _ = library.clearHistory()
            case "off": library.discardRoomPicture(for: visit)
            default: library.deleteItem(url: page)
            }
            #expect(RoomTileArt.shared.latestCover(path: path, width: width) == nil)
            let again = try watch(library, title: "Night Radio")
            #expect(library.saveRoomPicture(try jpeg(Self.blue), for: again) && library.recentItems.first?.thumbnailPath == path)
            #expect(!isRed(try firstFrame(session)), "\(way)")
            RoomTileArt.shared.forgetCovers(of: [path])
        }
    }

    @Test func aPictureWhoseFileIsGoneIsForgotten() async throws {
        try await withLibrary { library in
            let art = RoomTileArt(), visit = try watch(library), (model, following) = model(library, art: art)
            defer { withExtendedLifetime(following) {} }
            #expect(library.saveRoomPicture(try jpeg(Self.red), for: visit))
            #expect(await until { key(model.rooms.first) != nil })
            _ = await art.image(try #require(key(model.rooms.first)))
            let path = try #require(library.recentItems.first?.thumbnailPath)
            #expect(art.latestCover(path: path, width: RoomTileArt.Width.tile) != nil)
            try FileManager.default.removeItem(atPath: path)
            library.refreshRecent()
            #expect(await until { model.rooms.first?.cover == LiveRoomCover.none })
            #expect(art.latestCover(path: path, width: RoomTileArt.Width.tile) == nil && art.totalBytes == 0)
        }
    }

    private final class Asked: ObservableObject { @Published var key: RoomTileArt.Key; init(_ key: RoomTileArt.Key) { self.key = key } }
    private struct Picture: View {
        @ObservedObject var asked: Asked
        let art: RoomTileArt
        var body: some View { RoomTilePicture(wanted: .art(asked.key), seed: "x", art: art) { Color.green } }
    }

    /// However long the new file takes.
    @Test func aPictureThatIsReplacedStaysUntilTheNewOneIsMade() async throws {
        let go = DispatchSemaphore(value: 0), old = try jpeg(Self.red), new = try jpeg(Self.blue)
        func key(_ date: Double) -> RoomTileArt.Key { .cover(path: "room", modified: Date(timeIntervalSince1970: date), width: 656) }
        let art = RoomTileArt { asked in
            let isNew = asked == .cover(path: "room", modified: Date(timeIntervalSince1970: 2), width: 656)
            if isNew { _ = go.wait(timeout: .now() + 10) }
            return CGImageSourceCreateWithData((isNew ? new : old) as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
        let asked = Asked(key(1)), stage = await RoomPageStage(Picture(asked: asked, art: art), size: CGSize(width: 160, height: 90)); defer { stage.close() }
        @MainActor func shown() throws -> NSColor { try #require(try stage.picture().colorAt(x: 40, y: 40)?.usingColorSpace(.sRGB)) }
        #expect(await stage.until { (try? shown()).map(isRed) == true })
        asked.key = key(2)
        // The new one is held back: the old one is not to go meanwhile.
        for _ in 0..<20 {
            await stage.settle(1)
            #expect(isRed(try shown()))
            try await Task.sleep(for: .milliseconds(10))
        }
        go.signal()
        #expect(await stage.until { (try? shown()).map(isBlue) == true })
    }

    /// On the open page: every frame has a picture while one takes the place of another, a damaged file gives the blank, and a good one is shown again.
    @Test func thePageGoesFromOnePictureToTheNextWithoutAGapAndADamagedOneIsBlank() async throws {
        try await withPage { session, library in
            let visit = try watch(library, title: "Night Radio"), size = CGSize(width: 1180, height: 760)
            #expect(library.saveRoomPicture(try jpeg(Self.red), for: visit))
            let path = try #require(library.recentItems.first?.thumbnailPath)
            let stage = await RoomPageStage(LivePage(session: session, height: size.height).environment(\.roomFrame, RoomLayout.frame(windowSize: size, sidebarHidden: true)), size: size)
            defer { stage.close(); RoomTileArt.shared.forgetCovers(of: [path]) }
            // Of a corner of the tile, where the blank has neither letter nor words.
            @MainActor func shown() throws -> NSColor {
                let tile = try #require(stage.frames["live.room.0"]), picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / size.width
                return try #require(picture.colorAt(x: Int((tile.minX + 24) * scale), y: Int((tile.minY + 24) * scale))?.usingColorSpace(.sRGB))
            }
            @MainActor func waitFor(_ matches: (NSColor) -> Bool, always: (NSColor) -> Bool = { _ in true }) async throws -> Bool {
                for _ in 0..<1000 {
                    let colour = try shown()
                    #expect(always(colour), "\(colour)")
                    if matches(colour) { return true }
                    await stage.settle(1)
                    try await Task.sleep(for: .milliseconds(5))
                }
                return false
            }
            let platform = try #require(URL(string: Self.address).flatMap(LiveSiteRegistry.standard.detect)).platform, top = LiveRoomBlank.colours(platform.brandColorHex).top
            func isBlank(_ colour: NSColor) -> Bool {
                abs(colour.redComponent - top.redComponent) < 0.12 && abs(colour.greenComponent - top.greenComponent) < 0.12 && abs(colour.blueComponent - top.blueComponent) < 0.12
            }
            #expect(try await waitFor(isRed))
            #expect(library.saveRoomPicture(try jpeg(Self.blue), for: visit))
            #expect(try await waitFor(isBlue, always: { isRed($0) || isBlue($0) }))
            let good = try jpeg(Self.red)
            for damaged in [Data("no picture".utf8), good.prefix(good.count / 2), Data()] {
                // The library refuses an empty one; the disk may still leave one behind.
                try damaged.write(to: URL(fileURLWithPath: path), options: .atomic)
                library.refreshRecent()
                #expect(try await waitFor(isBlank), "\(damaged.count) bytes")
                #expect(RoomTileArt.shared.latestCover(path: path, width: RoomTileArt.Width.tile) == nil, "the one before is not the room's any more")
                #expect(library.saveRoomPicture(good, for: visit))
                #expect(try await waitFor(isRed))
            }
        }
    }
}
