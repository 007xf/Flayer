import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// The pages of the drives with the library's pictures: the wall of the sources, and the folders of a listing.
@Suite("Pictures of the drives", .serialized)
@MainActor struct DriveSourceWallTests {
    private static let size = CGSize(width: 1180, height: 760)
    private static var column: CGSize { CGSize(width: RoomLayout.frame(windowSize: size).contentWidth, height: size.height) }
    private static let root = URL(string: "https://drive.example/dav/")!
    private static let volumes = (0..<5).map { URL(fileURLWithPath: "/fixture/v\($0)") }

    /// Counts what it is asked, and answers with one poster.
    @MainActor private final class Library: DriveLibraryArtProviding {
        var poster: URL?
        var knows: (NetworkShareEntry) -> String? = { _ in nil }
        var still: URL?, isComplete = true
        private(set) var listings = 0, places = 0, stillQuestions = 0
        private var tell: AsyncStream<UInt64>.Continuation?
        func revisions() -> AsyncStream<UInt64> { AsyncStream { tell = $0; $0.yield(1) } }
        func change() { tell?.yield(2) }
        private func film(_ key: String) -> DriveArtFilm { DriveArtFilm(key: key, sortTitle: key, poster: poster, still: StoredStillQuery(key: key, memberKeys: [key], isSeries: true)) }
        func choices(below folder: URL, children: [NetworkShareEntry], levels: [DriveArtLevel]) async -> DriveArtAnswers<URL> {
            listings += 1
            return .init(Dictionary(uniqueKeysWithValues: children.compactMap { child in knows(child).map { (child.url, DriveArtChoice(films: [film($0)], isSingle: true)) } }), isComplete: isComplete)
        }
        func choices(at asked: [DriveArtPlace]) async -> DriveArtAnswers<String> {
            places += 1
            return .init(Dictionary(uniqueKeysWithValues: asked.dropFirst().map { ($0.id, DriveArtChoice(films: [film($0.id)], isSingle: true)) }), isComplete: isComplete)
        }
        func stills(_ queries: [StoredStillQuery]) async -> [String: URL] {
            stillQuestions += 1
            return still.map { file in Dictionary(queries.map { ($0.key, file) }, uniquingKeysWith: { first, _ in first }) } ?? [:]
        }
    }

    /// A drive that counts how often a folder is listed.
    private final class CountingDrive: RemoteDriveProvider, @unchecked Sendable {
        let id = "webdav-home", displayName = "Home", host = "drive.example"
        let rootFolder = RemoteDriveFolder(url: DriveSourceWallTests.root)
        let entries: [NetworkShareEntry]
        private let count = OSAllocatedUnfairLock(initialState: 0)
        var listed: Int { count.withLock { $0 } }
        init(entries: [NetworkShareEntry]) { self.entries = entries }
        func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { count.withLock { $0 += 1 }; return entries }
        func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { throw URLError(.notConnectedToInternet) }
        func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.notConnectedToInternet) }
        func ownership(of url: URL) -> Int? { url.host == host ? 1 : nil }
    }

    @MainActor private final class Rig {
        let folder: URL, session: FlayerSession, preferences: FlayerPreferencesStore, state: NASBrowserState
        let art = Library(), lookup = FakeDriveOnlineLookup(), drive: CountingDrive

        init(volumes: [URL] = [], entries: [NetworkShareEntry] = []) throws {
            let drive = CountingDrive(entries: entries)
            self.drive = drive
            folder = try ArtworkTestSupport.scratchFolder("drive-wall")
            let poster = folder.appendingPathComponent("poster.jpg")
            try ArtworkTestSupport.jpeg().write(to: poster)
            art.poster = poster
            let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library))
            preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
            session.attachedPreferences = preferences
            var services = DriveBrowserServices.fakes(lookup: lookup)
            services.art = art
            state = NASBrowserState(environment: NASBrowserEnvironment(
                mounter: FakeShareMounter(mountPoint: folder), playlist: session.controller.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { volumes }, drives: { entries.isEmpty ? [] : [drive] }), services: services)
            state.lookupPolicy = { DrivePicturePolicy(persistHistory: true, onlineMatching: true) }
        }
        func page(_ size: CGSize = DriveSourceWallTests.size, model: RoomStage? = nil) -> some View {
            DriveBrowserView(session: session, host: .page, state: state, preferences: preferences)
                .environment(\.roomFrame, RoomLayout.frame(windowSize: size)).environment(\.roomStage, model)
        }
        func monitor() -> FlayerWindowController { session.driveBrowser = state; return RoomPageStage.monitor(for: session, page: .drives) }
        func close() {
            #expect(FlayerDialog.frontDialogWindow == nil)
            session.controller.library.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func folder(_ name: String) -> NetworkShareEntry { NetworkShareEntry(url: Self.root.appendingPathComponent(name, isDirectory: true), name: name, kind: .folder, size: nil, modified: nil) }
    /// As a person does: the drive is chosen, and lists its first folder.
    private func open(_ rig: Rig) {
        rig.state.refreshDrives()
        rig.state.selectDrive(rig.drive.id)
    }

    // MARK: The wall of the sources

    @Test func theSourcesAreAWallOfWidePicturesAndEachOpensByAClick() async throws {
        for index in [0, 1, 4] {
            let rig = try Rig(volumes: Self.volumes)
            defer { rig.close() }
            rig.state.seedForSnapshot(selection: nil, volumes: Self.volumes)
            let model = RoomStage(), stage = await RoomPageStage(rig.page(model: model), size: Self.column)
            defer { stage.close() }
            let keys = Self.sources(rig)
            // The third row is built when it is scrolled to.
            #expect(await stage.until { keys.prefix(4).allSatisfy { stage.frames[$0] != nil } })
            let frame = RoomLayout.frame(windowSize: Self.size), wall = frame.sourceWall(), tiles = keys.prefix(4).compactMap { stage.frames[$0] }
            try #require(wall.columns == 2 && tiles.count == 4)
            for (place, tile) in tiles.enumerated() {
                #expect(abs(tile.width - wall.width) <= 0.5 && tile.height > wall.width * 9 / 16, "\(tile)")
                #expect(abs(tile.minX - tiles[place % 2].minX) <= 0.5 && abs(tile.minY - tiles[place - place % 2].minY) <= 0.5, "\(place): \(tile)")
            }
            #expect(tiles[1].minX >= tiles[0].maxX && tiles[2].minY >= tiles[0].maxY)
            #expect(await stage.until { model.focus == .soft }, "the ground is out of focus behind pictures")
            #expect(await stage.until { rig.state.sourcePictures.count == 5 })
            #expect(rig.art.places == 1 && rig.art.stillQuestions == 1, "one question for all of them")
            #expect(rig.state.sourcePictures[Self.ids(rig)[0]] == NASBrowserState.SourcePicture.none, "nothing is known of the first")
            #expect(rig.state.sourcePictures[Self.ids(rig)[1]] == .films(.init(posters: [try #require(rig.art.poster)])))
            // On the picture, not on the words.
            if index == 4 { try await stage.scroll(to: 400); #expect(await stage.until { stage.frames[keys[4]] != nil }) }
            let tile = try #require(stage.frames[keys[index]])
            try await stage.click(at: CGPoint(x: tile.midX, y: tile.minY + 40))
            #expect(await stage.until { rig.state.selection == .volume(Self.volumes[index]) }, "\(index): \(String(describing: rig.state.selection))")
        }
    }
    private static func ids(_ rig: Rig) -> [String] {
        DriveSourceCatalog.groups(driveRows: [], shares: [], mountedShares: [], volumes: volumes, servers: []).flatMap(\.items).map(\.id)
    }
    private static func sources(_ rig: Rig) -> [String] { ids(rig).map { "drive.source." + $0 } }

    @Test func theArrowsGoInFourDirectionsReturnOpensAndTheWayBackLeadsToTheSame() async throws {
        // Real folders: a volume is listed from the disk.
        let base = try ArtworkTestSupport.scratchFolder("drive-wall-volumes"), volumes = (0..<5).map { base.appendingPathComponent("v\($0)", isDirectory: true) }
        defer { try? FileManager.default.removeItem(at: base) }
        for volume in volumes { for name in ["a", "b"] { try FileManager.default.createDirectory(at: volume.appendingPathComponent(name), withIntermediateDirectories: true) } }
        let rig = try Rig(volumes: volumes)
        defer { rig.close() }
        rig.session.ui.keyboardFocus.setKeyboardNavigating(true)
        rig.state.seedForSnapshot(selection: nil, volumes: volumes)
        let stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        #expect(await stage.until { stage.frames["drive.source.volume:" + volumes[3].path] != nil })
        // To the wall by Tab, then to its first tile. Left and Up leave nothing at its corner. A key pressed in the words before chooses there, so only Tab is used.
        stage.window.makeFirstResponder(nil)
        var opened = false
        for stops in 2...14 where !opened {
            stage.window.makeFirstResponder(nil)
            await stage.settle()
            for _ in 0..<stops { try await stage.tab() }
            // Down, Right, Up, Left, Right, Down: from the first tile to the fourth.
            for (key, code) in [("\u{F701}", UInt16(125)), ("\u{F703}", 124), ("\u{F700}", 126), ("\u{F702}", 123), ("\u{F703}", 124), ("\u{F701}", 125)] {
                try await stage.press(key, code: code)
                if !rig.state.isRoot { break }
            }
            // Return on the first stop that is a tile: the way there was from the first one.
            if rig.state.isRoot {
                try await stage.press("\r", code: 36)
                opened = !rig.state.isRoot && rig.state.form == nil
            }
            if !opened {
                if !rig.state.isRoot { rig.state.goRoot() }
                rig.state.form = nil
                rig.session.ui.overlay = .none
                #expect(await stage.until { rig.state.isRoot && stage.frames["drive.source.volume:" + volumes[3].path] != nil })
                await stage.settle()
            }
        }
        try #require(opened && rig.state.selection == .volume(volumes[3]), "\(String(describing: rig.state.selection))")
        #expect(await stage.until { rig.state.hasKeyboardItemFocus })
        try await stage.press("\u{7F}", code: 51)
        #expect(await stage.until { rig.state.isRoot && stage.frames["drive.source.volume:" + volumes[2].path] != nil })
        #expect(await stage.until { stage.window.firstResponder !== stage.window }, "the wall takes the keyboard")
        await stage.settle()
        // The fourth has the keyboard again: Left is the third.
        try await stage.press("\u{F702}", code: 123)
        try await stage.press(" ", code: 49)
        #expect(await stage.until { rig.state.selection == .volume(volumes[2]) }, "\(String(describing: rig.state.selection))")
        await rig.session.controller.shutdown()
    }

    @Test func aNarrowWindowWithLargeTextKeepsTheWallInside() async throws {
        for (width, scale) in [(CGFloat(520), CGFloat(1)), (520, FlayerTextSize.largest.scale), (640, 1)] {
            let rig = try Rig(volumes: Self.volumes)
            defer { rig.close() }
            rig.state.seedForSnapshot(selection: nil, volumes: Self.volumes)
            let size = CGSize(width: width, height: 700), content = RoomLayout.frame(windowSize: size).contentWidth
            let stage = await RoomPageStage(rig.page(size), size: CGSize(width: content, height: 700), textScale: scale)
            defer { stage.close() }
            let tiles = Self.sources(rig).compactMap { stage.frames[$0] }
            #expect(!tiles.isEmpty && tiles.allSatisfy { $0.minX >= 0 && $0.maxX <= content }, "\(width) \(scale): \(tiles)")
        }
    }

    // MARK: The folders of a listing

    /// The whole point of asking the library: opening, sorting, filtering, changing the layout and scrolling ask it nothing more, list nothing and send nothing.
    @Test func fiveHundredFoldersAskTheLibraryOnceAndNothingElse() async throws {
        // Names that would be looked up online.
        let files = (0..<500).map { folder(String(format: "Film %03d (2020)", $0)) }
        let rig = try Rig(entries: files)
        defer { rig.close() }
        rig.art.knows = { $0.name }
        open(rig)
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { rig.state.files.count == 500 })
        func has(_ entry: NetworkShareEntry) -> Bool { if case .picture? = rig.state.folderArtModel(for: entry)?.state { return true } else { return false } }
        #expect(await stage.until { has(files[0]) })
        rig.preferences.value.driveBrowserSort = DriveBrowserSort(field: .name, ascending: false)
        #expect(await stage.until { has(files[499]) })
        rig.preferences.value.driveBrowserLayout = .list
        // Time for a question that must not be asked; so is the wait further down.
        try await Task.sleep(for: .milliseconds(500))
        try await stage.scroll(to: 4000)
        await stage.settle()
        rig.state.filter = "Film 25"
        #expect(await stage.until { has(files[255]) })
        rig.preferences.value.driveBrowserLayout = .grid
        try await Task.sleep(for: .milliseconds(500))
        #expect(rig.art.listings == 1 && rig.art.stillQuestions == 1, "\(rig.art.listings) \(rig.art.stillQuestions)")
        #expect(rig.drive.listed == 1 && rig.lookup.sentQueries.isEmpty && rig.lookup.fetchedImages.isEmpty, "\(rig.drive.listed) \(rig.lookup.sentQueries.count)")
        // The library changed: one more question, and what is on screen stays.
        rig.art.change()
        #expect(await stage.until { rig.art.listings == 2 })
        #expect(rig.lookup.sentQueries.isEmpty)
    }

    /// The same listing with a library that knows none of it does ask online: the counter above can count.
    @Test func aFolderTheLibraryDoesNotKnowIsLookedUpByItsName() async throws {
        let files = [folder("Film A (2020)"), folder("Film B (2020)")]
        let rig = try Rig(entries: files)
        defer { rig.close() }
        rig.art.knows = { $0.name.contains("A") ? "a" : nil }
        open(rig)
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { rig.lookup.sentQueries.count == 1 })
        // Time for a second question that must not be sent.
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.lookup.sentQueries.count == 1 && rig.drive.listed == 1)
        #expect(await stage.until { rig.state.folderArtModel(for: files[1])?.state == DriveFolderArt.State.none }, "nobody has a picture: the blank")
    }

    @Test func fourSeasonsOfOneSeriesSayWhichTheyAre() async throws {
        let names = ["星环战记 第1季", "星环战记 S02", "Season 3", "特别篇"], alone = folder("晴空物语 第2季"), plain = folder("花絮") // l10n-ignore
        let files = names.map(folder) + [alone, plain]
        let rig = try Rig(entries: files)
        defer { rig.close() }
        rig.art.knows = { $0.name == alone.name ? "other" : "series" }
        open(rig)
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { rig.state.folderArtModel(for: files[0])?.season != nil })
        let seasons = files.map { rig.state.folderArtModel(for: $0)?.season }
        #expect(seasons == [1, 2, 3, 0, nil, nil], "\(seasons)")
    }

    /// A still or a poster of the library goes onto the ground in full; a collage never does, only its first film.
    @Test func theGroundGetsAStillOrOnePoster() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("drive-ground")
        defer { try? FileManager.default.removeItem(at: folder) }
        let wide = folder.appendingPathComponent("w.jpg"), tall = folder.appendingPathComponent("t.jpg"), broken = folder.appendingPathComponent("b.jpg")
        try ArtworkTestSupport.jpeg(width: 1600, height: 900).write(to: wide); try ArtworkTestSupport.jpeg().write(to: tall); try Data("no".utf8).write(to: broken)
        let tiles = RoomTileArt()
        if case .wide(let image, nil)? = await DriveFolderArt(online: nil, answer: .init(still: wide, posters: [tall]), tiles: tiles).ground() { #expect(image.size.width == 1600) } else { Issue.record("no still") }
        if case .poster(let image)? = await DriveFolderArt(online: nil, answer: .init(posters: [tall, tall, tall]), tiles: tiles).ground() { #expect(image.size.width < image.size.height) } else { Issue.record("no poster") }
        #expect(await DriveFolderArt(online: nil, answer: .init(), tiles: tiles).ground() == nil)

        // A file that cannot be read leaves the next picture, and nothing leaves the blank.
        let next = DriveFolderArt(online: nil, answer: .init(still: broken, posters: [tall]), tiles: tiles)
        next.appear()
        #expect(await Self.wait { if case .picture = next.state { return true } else { return false } })
        next.disappear()
        #expect(next.state == .waiting, "out of sight it holds no picture")
        let none = DriveFolderArt(online: nil, answer: .init(still: broken), tiles: tiles)
        none.appear()
        #expect(await Self.wait { none.state == .none })
        let unasked = DriveFolderArt(online: nil, answer: nil, tiles: tiles)
        unasked.appear()
        #expect(unasked.shown == .waiting, "quiet until somebody has answered")
        unasked.take(.init())
        #expect(unasked.state == .none)
    }

    // MARK: Waiting, giving up and trying the next

    /// Neither the letter nor the net while the library may still know the folder.
    @Test func aFolderAndASourceWaitWhileTheLibraryIsStillBeingRead() async throws {
        let files = [folder("Film A (2020)"), folder("Film B (2020)")]
        let rig = try Rig(entries: files)
        defer { rig.close() }
        rig.art.isComplete = false
        rig.art.knows = { $0.name.contains("A") ? "a" : nil }
        open(rig)
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { rig.art.listings == 1 })
        // Longer than a folder waits before it is looked up: it must not be.
        try await Task.sleep(for: .milliseconds(500))
        #expect(rig.lookup.sentQueries.isEmpty && rig.state.folderArtModel(for: files[1])?.shown == .waiting)
        rig.art.isComplete = true
        rig.art.change()
        #expect(await stage.until { rig.lookup.sentQueries.count == 1 })
        let places = [DriveArtPlace(id: "first"), DriveArtPlace(id: "second")]
        rig.art.isComplete = false
        await rig.state.readLibraryArt(.init(places: places, revision: 100))
        #expect(rig.state.sourcePictures.keys.sorted() == ["second"], "nothing is said of the first")
        rig.art.isComplete = true
        await rig.state.readLibraryArt(.init(places: places, revision: 101))
        #expect(rig.state.sourcePictures["first"] == NASBrowserState.SourcePicture.none)
    }

    @Test func aLookUpThatHasBegunIsGivenUpWhenTheLibraryHasThePicture() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("drive-give-up")
        defer { try? FileManager.default.removeItem(at: folder) }
        let poster = folder.appendingPathComponent("p.jpg")
        try ArtworkTestSupport.jpeg().write(to: poster)
        for givesUp in [true, false] {
            let lookup = FakeDriveOnlineLookup(), query = try #require(DriveFolderLookupRule.query(forFolderName: "Film A (2020)", parents: []))
            let online = DriveFolderPicture(query: query, lookup: lookup, policy: { DrivePicturePolicy(persistHistory: true, onlineMatching: true) },
                                            sleep: { _ in try await Task.sleep(for: .milliseconds(100)) }, decode: { _, _ in nil })
            let art = DriveFolderArt(online: online, answer: .init(), tiles: RoomTileArt())
            art.appear()
            #expect(online.isRunning)
            if givesUp { art.take(.init(posters: [poster])) }
            if givesUp {
                // Longer than the look-up waits: nothing may be sent.
                try await Task.sleep(for: .milliseconds(300))
                #expect(lookup.sentQueries.isEmpty)
            } else { #expect(await Self.wait { lookup.sentQueries.count == 1 }) }
            if givesUp { #expect(await Self.wait { if case .picture = art.state { return true } else { return false } }) }
            art.disappear()
        }
    }

    /// The files of a picture may be gone by the time the tiles become wider.
    @Test func aWiderFolderWhoseFilesAreGoneKeepsItsPictureAndStaysOffline() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("drive-wider")
        defer { try? FileManager.default.removeItem(at: folder) }
        let still = folder.appendingPathComponent("s.jpg"), broken = folder.appendingPathComponent("b.jpg")
        try ArtworkTestSupport.jpeg(width: 1600, height: 900).write(to: still); try Data("no".utf8).write(to: broken)
        func picture(_ art: DriveFolderArt) -> NSImage? { if case .picture(let image) = art.state { return image } else { return nil } }
        let lookup = FakeDriveOnlineLookup(), query = try #require(DriveFolderLookupRule.query(forFolderName: "Film A (2020)", parents: []))
        let online = DriveFolderPicture(query: query, lookup: lookup, policy: { DrivePicturePolicy(persistHistory: true, onlineMatching: true) }, sleep: { _ in }, decode: { _, _ in nil })
        var width = 320
        let art = DriveFolderArt(online: online, answer: .init(still: still), tiles: RoomTileArt()) { width }
        art.appear()
        #expect(await Self.wait { picture(art) != nil })
        let first = try #require(picture(art))
        width = 640
        art.sharpen()
        #expect(await Self.wait { picture(art) !== first && picture(art) != nil }, "as long as the file is there it becomes sharper")
        let sharp = try #require(picture(art))
        try FileManager.default.removeItem(at: still)
        width = 960
        art.sharpen()
        // Time for a look-up that must not be made.
        try await Task.sleep(for: .milliseconds(300))
        #expect(picture(art) === sharp && lookup.sentQueries.isEmpty && !online.isRunning)
        // It comes into sight again, and nobody knows it now.
        art.disappear()
        art.appear()
        #expect(await Self.wait { lookup.sentQueries.count == 1 })
        art.disappear()
        // Another answer that fails does not leave the picture of the one before, also when the tiles become wider meanwhile.
        for isWidened in [false, true] {
            try ArtworkTestSupport.jpeg(width: 1600, height: 900).write(to: still)
            let changed = DriveFolderArt(online: nil, answer: .init(still: still), tiles: RoomTileArt()) { width }
            changed.appear()
            #expect(await Self.wait { picture(changed) != nil })
            changed.take(.init(posters: [broken]))
            if isWidened { width += 1; changed.sharpen() }
            #expect(await Self.wait { changed.state == .none }, "widened: \(isWidened)")
        }
    }

    /// The stored stills came from the online services: they go with the permission, and the poster takes their place.
    @Test func aStillGoesWithThePermissionAndThePosterTakesItsPlace() async throws {
        let rig = try Rig(entries: [folder("Film A (2020)")])
        defer { rig.close() }
        rig.art.knows = { _ in "a" }
        rig.art.still = try #require(rig.art.poster)
        open(rig)
        #expect(await Self.wait { rig.state.files.count == 1 })
        func policy(_ allowed: Bool) -> DrivePicturePolicy { DrivePicturePolicy(persistHistory: true, onlineMatching: allowed) }
        func ask(after last: NSImage? = nil) async -> DriveFolderArt.State? {
            await rig.state.readLibraryArt(rig.state.artInput(places: []))
            let model = rig.state.folderArtModel(for: rig.state.files[0])
            model?.appear()
            _ = await Self.wait { if case .picture(let image)? = model?.state { return image !== last } else { return false } }
            return model?.state
        }
        rig.state.applyPicturePolicy(policy(true))
        let first = rig.state.artInput(places: []), wide = await ask()
        rig.art.still = nil
        rig.state.applyPicturePolicy(policy(false))
        #expect(rig.state.artInput(places: []) != first, "the page asks again")
        guard case .picture(let a)? = wide else { Issue.record("no still"); return }
        let poster = await ask(after: a)
        #expect(rig.art.listings == 2)
        guard case .picture(let b)? = poster else { Issue.record("no poster"); return }
        #expect(a !== b)
        rig.state.applyPicturePolicy(policy(false))
        #expect(rig.state.artRevision == 1, "the same policy again is no news")
    }

    @Test func aTileTriesItsNextPictureWhenTheBestCannotBeRead() async throws {
        let still = RoomTileArt.Key.still(path: "/broken.jpg", width: 64), poster = RoomTileArt.Key.poster(path: "/p.jpg", width: 64)
        let asked = OSAllocatedUnfairLock<[RoomTileArt.Key]>(initialState: [])
        let art = RoomTileArt { key in
            asked.withLock { $0.append(key) }
            return key == poster ? FlayerRenderTileArt.cover(.city, size: CGSize(width: 64, height: 36)) : nil
        }
        let stage = await RoomPageStage(RoomTilePicture(wanted: .art(still), next: [poster], seed: "x", art: art) { Color.black }, size: CGSize(width: 64, height: 36))
        defer { stage.close() }
        #expect(await stage.until { art.cached(poster) != nil })
        #expect(asked.withLock { $0 } == [still, poster])
    }

    // MARK: The tile of a source

    @Test func neighboursWithoutAPictureHaveDifferentColours() throws {
        func palettes(_ seeds: [String]) -> [Int] { seeds.map { GeneratedPosterRenderer.style(forSeed: $0).palette } }
        // Two names of one colour, as `PikPak` and `Living room` were.
        let names = (0..<40).map { "Source \($0)" }, first = palettes(names)[0]
        let twin = try #require(names.dropFirst().first { palettes([$0])[0] == first })
        let seeds = DriveSourceWall.seeds([names[0], twin])
        #expect(seeds[0] == names[0] && Set(palettes(seeds)).count == 2)
        let twelve = DriveSourceWall.seeds(Array(names.prefix(12)))
        #expect(Set(palettes(twelve)).count == GeneratedPosterRenderer.paletteCount)
        #expect(DriveSourceWall.seeds(Array(names.prefix(12)) + ["later"]).prefix(12) == twelve[...], "one more at the end changes none before it")
    }

    @Test func aCaptionThatDoesNotFitSaysTheState() {
        let short = "SMB · OK", long = "Compartilhamento SMB · Clique para conectar agora mesmo" // l10n-ignore
        #expect(!DriveSourceWall.saysStateAlone([short], width: 229, textScale: 1))
        #expect(DriveSourceWall.saysStateAlone([short, long], width: 229, textScale: 1), "one decides for the wall")
        #expect(!DriveSourceWall.saysStateAlone([short, long], width: 441, textScale: 1))
        #expect(!DriveSourceWall.saysStateAlone([long], width: 229, textScale: 1.5), "two lines are there")
    }

    @Test func eachSourceIsNamedAsOne() {
        func kind(_ kind: DriveSourceItem.Kind, _ server: MediaServerKind? = nil) -> String {
            DriveSourceItem(id: "x", kind: kind, title: "x", status: .browsable, place: .drive("x")).kindText(server: server)
        }
        #expect(kind(.server, .jellyfin) == "Jellyfin" && kind(.server, .emby) == "Emby")
        #expect(FlayerL10n.render("网盘", language: .en, context: "source") == "Cloud Drive") // l10n-ignore
        #expect(FlayerL10n.render("SMB 共享", language: .en, context: "source") == "SMB Share") // l10n-ignore
        #expect(kind(.volume) == "网络卷") // l10n-ignore
    }

    /// The lower corner of a collage holds a poster's title.
    @Test func theSignOfAFolderStandsAtTheTopOfACollageAndNothingFillsItsGaps() throws {
        func picture(_ strips: Int, _ image: CGImage) throws -> NSBitmapImageRep {
            let face = DriveFolderFace(name: "x", image: NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height)), strips: strips).frame(width: 160, height: 90)
            return NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: face).cgImage))
        }
        func flat(_ alpha: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: alpha)); context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
            return try #require(context.makeImage())
        }
        func isBare(_ picture: NSBitmapImageRep, y: Int) throws -> Bool {
            // In the disc of the sign, beside its glyph; and the picture far from it.
            let here = try #require(picture.colorAt(x: 12, y: y)?.usingColorSpace(.sRGB)), there = try #require(picture.colorAt(x: 100, y: 45)?.usingColorSpace(.sRGB))
            return abs(here.redComponent - there.redComponent) < 0.05
        }
        let one = try picture(1, flat(1)), three = try picture(3, flat(1))
        #expect(try isBare(one, y: 20) && !isBare(one, y: 70))
        #expect(try !isBare(three, y: 20) && isBare(three, y: 70))
        #expect(try picture(3, flat(0)).colorAt(x: 100, y: 45)?.alphaComponent == 0)
        #expect(try picture(1, flat(0)).colorAt(x: 100, y: 45)?.alphaComponent != 0)
    }

    private static func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}
