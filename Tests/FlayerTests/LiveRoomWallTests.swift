import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The tiles of the rooms watched lately: their words, their pictures and what stands there without one.
@MainActor
@Suite("Live room wall")
struct LiveRoomWallTests {
    private nonisolated static let address = "https://live.bilibili.com/21452505"

    // MARK: Words

    private func room(_ address: String = Self.address, title: String = "", streamer: String = "", cover: LiveRoomCover = .none, played: Date? = nil) throws -> LiveRoom {
        let url = try #require(URL(string: address)), match = LiveSiteRegistry.standard.detect(url)
        var item = Flayer.LibraryItem(url: url, title: title)
        item.artist = streamer
        item.lastPlayed = played
        return LiveRoom(item: item, platform: try #require(match?.platform), roomID: match?.roomID, cover: cover)
    }

    private func data(_ room: LiveRoom) -> LiveRoomTileData {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Singapore") ?? .current
        return LiveRoomTileData.make(room, now: Date(timeIntervalSince1970: 1_772_000_000), calendar: calendar, locale: Locale(identifier: "en"))
    }

    @Test func theStreamerComesFirstAndThenTheRoom() throws {
        let made = data(try room(title: "Finishing the old one", streamer: "Arcade Corner", played: Date(timeIntervalSince1970: 1_772_000_000 - 30 * 3600)))
        let platform = try #require(LiveSiteRegistry.standard.detect(URL(string: Self.address)!)).platform
        #expect(made.title == "Arcade Corner" && made.caption == "Finishing the old one")
        #expect(made.footnote == "\(platform.displayName) · \(FL("昨天"))" && made.dot == platform.brandColorHex)
        #expect(made.spokenValue == "Finishing the old one, \(platform.displayName), \(FL("昨天"))")
    }

    @Test func theNumberOfARoomIsNotItsTitle() throws {
        #expect(data(try room(title: "21452505", streamer: "Arcade Corner")).caption == nil)
        #expect(data(try room("https://www.twitch.tv/FixtureRoom", title: "fixtureroom", streamer: "Harbor Cam")).caption == nil, "in small letters too")
        #expect(data(try room(title: "Same", streamer: "Same")).caption == nil, "nothing is said twice")
        let nobody = data(try room(title: "Night Radio"))
        #expect(nobody.title == "Night Radio" && nobody.caption == nil, "without a streamer the room's title is the name")
        // An old record: the title the library gave it is the end of the address.
        let old = data(try room())
        #expect(old.title == FL("房间 \("21452505")") && old.caption == nil && old.number == nil && old.picture == .none)
        #expect(!old.footnote.isEmpty && !old.footnote.contains("·"), "no day is known: \(old.footnote)")
        #expect(data(try room(title: "  ", streamer: " \n")).title == old.title)
    }

    /// The tile cuts a long room title; resting the pointer on it shows all of it.
    @Test func theTooltipSaysTheWholeTitleAndThenTheAddress() throws {
        let long = String(repeating: "Finishing the old one, ", count: 6) + "at last"
        let made = data(try room(title: long, streamer: "Arcade Corner", played: Date(timeIntervalSince1970: 1_772_000_000 - 30 * 3600)))
        #expect(made.help.hasPrefix("Arcade Corner, \(long), ") && made.help.contains(FL("昨天")) && made.help.hasSuffix(Self.address), "\(made.help)")
        #expect(made.number == "21452505", "a room with a name of its own has its number in the picture")
        #expect(data(try room()).help.hasPrefix(FL("房间 \("21452505")")))
    }

    @Test func thePlatformsOfARowStandOnOneLine() async throws {
        #expect([0, 1, 2, 3, 4].map { LiveRoomWall.rowHasCaption([false, true, false, false, false], at: $0, columns: 2) } == [true, true, false, false, false])
        #expect(!LiveRoomWall.rowHasCaption([false], at: 0, columns: 0))
        func height(_ caption: String?, reserves: Bool, lines: Int, scale: CGFloat) -> CGFloat {
            NSHostingView(rootView: FlayerPosterTile(title: "Room", caption: caption, aspect: 16 / 9, pictureContent: AnyView(Color.black), size: .feature, captionLineLimit: lines,
                                                     reservesCaption: reserves, footnote: "Twitch", footnoteDot: 0x9146FF) {}
                .frame(width: 200).environment(\.flayerTextScale, scale).flayerFamilyRoot(.room)).fittingSize.height
        }
        // The footnote is the last line, so it stands where the height ends.
        for (lines, scale) in [(1, 1.0), (2, 1.5)] as [(Int, CGFloat)] {
            #expect(height(nil, reserves: true, lines: lines, scale: scale) == height("Title", reserves: true, lines: lines, scale: scale), "\(scale)")
            #expect(height(nil, reserves: false, lines: lines, scale: scale) < height("Title", reserves: false, lines: lines, scale: scale), "a row without any room title has no gap")
        }
    }

    @Test func aCoverIsAskedForByItsDate() throws {
        let date = Date(timeIntervalSince1970: 1000)
        #expect(data(try room(cover: .unread(path: "/x.jpg"))).picture == .waiting)
        #expect(data(try room(cover: .file(path: "/x.jpg", modified: date))).picture == .art(.cover(path: "/x.jpg", modified: date, width: RoomTileArt.Width.tile)))
    }

    // MARK: The rooms

    private func withFolder(_ run: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-wall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await run(folder)
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func item(_ address: String, cover: URL?, hoursAgo: Double = 1) throws -> Flayer.LibraryItem {
        var item = Flayer.LibraryItem(url: try #require(URL(string: address)), title: "Room")
        item.kind = "url"
        item.thumbnailPath = cover?.path
        item.lastPlayed = Date(timeIntervalSinceNow: -hoursAgo * 3600)
        return item
    }

    @Test func aCoverWithANewDateIsANewPictureThoughTheLibrarySaysTheSame() async throws {
        try await withFolder { folder in
            func write(_ film: FlayerRenderTileArt.Film, _ date: Double) -> URL {
                FlayerRenderTileArt.write(FlayerRenderTileArt.cover(film, size: CGSize(width: 64, height: 36)), to: folder.appendingPathComponent("room.jpg"), modified: Date(timeIntervalSince1970: date))
            }
            let file = write(.city, 1000), items = [try item(Self.address, cover: file), try item("https://www.huya.com/660000", cover: folder.appendingPathComponent("gone.jpg"), hoursAgo: 2)]
            let model = LiveRoomsModel(items: items, detector: .standard)
            #expect(model.rooms.map(\.cover) == [.unread(path: file.path), .unread(path: folder.appendingPathComponent("gone.jpg").path)], "no file is touched before the first frame")
            var published = 0
            let watching = model.$rooms.dropFirst().sink { _ in published += 1 }
            defer { watching.cancel() }
            model.take(items)
            #expect(await until { model.rooms.first?.cover == .file(path: file.path, modified: Date(timeIntervalSince1970: 1000)) })
            #expect(model.rooms.last?.cover == LiveRoomCover.none, "its file is missing")
            #expect(published == 1)
            _ = write(.train, 2000)
            model.take(items)
            #expect(model.rooms.first?.cover == .file(path: file.path, modified: Date(timeIntervalSince1970: 1000)), "the old picture stays until the file has been looked at")
            #expect(await until { model.rooms.first?.cover == .file(path: file.path, modified: Date(timeIntervalSince1970: 2000)) })
            let before = published
            model.take(items)
            // Nothing is to be published: the look at the files has no delay of its own and is over long before.
            try await Task.sleep(for: .milliseconds(200))
            #expect(published == before && model.rooms.first?.cover == .file(path: file.path, modified: Date(timeIntervalSince1970: 2000)))
            // The missing file is there after all.
            FlayerRenderTileArt.write(FlayerRenderTileArt.cover(.desert, size: CGSize(width: 64, height: 36)), to: folder.appendingPathComponent("gone.jpg"), modified: Date(timeIntervalSince1970: 3000))
            model.take(items)
            #expect(await until { model.rooms.last?.cover == .file(path: folder.appendingPathComponent("gone.jpg").path, modified: Date(timeIntervalSince1970: 3000)) })
        }
    }

    // MARK: Without a picture

    @Test func whiteTextIsReadableOnTheGroundOfEveryPlatform() {
        let platforms = LivePlatformMatcher.catalog
        #expect(platforms.count > 30)
        for platform in platforms {
            for contrast in [false, true] {
                let ground = LiveRoomBlank.colours(platform.brandColorHex, increasedContrast: contrast)
                #expect(DriveGeneratedGround.whiteContrast(over: ground.top) >= 4.5, "\(platform.id)")
                #expect(DriveGeneratedGround.whiteContrast(over: ground.bottom) > DriveGeneratedGround.whiteContrast(over: ground.top), "\(platform.id)")
                // One family with the cards of films: never brighter or stronger than those.
                #expect(ground.top.brightnessComponent <= 0.501 && ground.top.saturationComponent <= 0.541, "\(platform.id)")
            }
        }
    }

    // MARK: On screen

    @Test func theArrowsGoFromTileToTileAndReturnAndSpaceOpenTheRoom() async throws {
        let rooms = [try room(title: "One"), try room("https://www.huya.com/660000", title: "Two"), try room("https://www.douyu.com/60937", title: "Three")]
        var opened: [String] = []
        let stage = await RoomPageStage(LiveRoomWall(rooms: rooms, columns: 2, tileWidth: 240, gap: 18) { opened.append($0.title) }.padding(40), size: CGSize(width: 700, height: 620))
        defer { stage.close() }
        let one = try #require(stage.frames["live.room.0"]), two = try #require(stage.frames["live.room.1"]), three = try #require(stage.frames["live.room.2"])
        #expect(one.minY == two.minY && three.minX == one.minX && three.minY == max(one.maxY, two.maxY) + LiveRoomWall.rowGap)
        try await stage.tab()
        try await stage.press("\r", code: 36)
        #expect(opened == ["One"])
        try await stage.press("\u{F703}", code: 124)
        try await stage.press(" ", code: 49)
        #expect(opened == ["One", "Two"])
        try await stage.press("\u{F702}", code: 123)
        try await stage.press("\u{F701}", code: 125)
        try await stage.press("\r", code: 36)
        #expect(opened == ["One", "Two", "Three"])
    }

    @Test func aPictureInMemoryIsThereInTheFirstFrameAndABlankSaysThePlatform() async throws {
        let art = RoomTileArt { _ in FlayerRenderTileArt.cover(.city, size: CGSize(width: 64, height: 36)) }
        let key = RoomTileArt.Key.cover(path: "/x.jpg", modified: .distantPast, width: RoomTileArt.Width.tile)
        func shown(_ wanted: RoomTilePicture<LiveRoomBlank>.Wanted) throws -> NSColor {
            let renderer = ImageRenderer(content: RoomTilePicture(wanted: wanted, seed: "x", art: art) { LiveRoomBlank(platform: "", number: nil, brandHex: 0x00FF00) }.frame(width: 64, height: 36))
            let picture = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            return try #require(picture.colorAt(x: 3, y: 3)?.usingColorSpace(.sRGB))
        }
        let waiting = try shown(.art(key)), blank = try shown(.none)
        #expect(DriveGeneratedGround.luminance(waiting) < 0.05, "quiet and dark while it is read")
        #expect(blank.greenComponent > blank.redComponent + 0.2)
        _ = await art.image(key)
        #expect(try shown(.art(key)) != waiting)
    }
}
