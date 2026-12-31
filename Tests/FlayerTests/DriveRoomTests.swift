import AppKit
import Combine
import SwiftUI
import Testing
@testable import Flayer

/// The drives on the ground of the window: the sources in words and pictures, folders as lines, their pictures on the ground.
@Suite("Drives in the room", .serialized)
@MainActor struct DriveRoomTests {
    private static let size = CGSize(width: 1180, height: 760)
    /// The content column of that window.
    private static var column: CGSize { CGSize(width: RoomLayout.frame(windowSize: size).contentWidth, height: size.height) }
    private static let root = URL(fileURLWithPath: "/fixture/volume")

    @MainActor private final class Rig {
        let folder: URL
        let session: FlayerSession
        let preferences: FlayerPreferencesStore
        let state: NASBrowserState
        var opened = 0

        init(volumes: [URL] = [DriveRoomTests.root], drives: [any RemoteDriveProvider] = [], services: DriveBrowserServices = .fakes()) throws {
            folder = try ArtworkTestSupport.scratchFolder("drive-room")
            let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library))
            preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
            session.attachedPreferences = preferences
            state = NASBrowserState(environment: NASBrowserEnvironment(
                mounter: FakeShareMounter(mountPoint: folder), playlist: session.controller.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "fixture") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { volumes }, drives: { drives }), services: services)
        }

        func page(model: RoomStage? = nil, size: CGSize = DriveRoomTests.size) -> some View {
            DriveBrowserView(session: session, host: .page, state: state, preferences: preferences)
                .environment(\.roomFrame, RoomLayout.frame(windowSize: size)).environment(\.roomStage, model)
        }

        /// The window's own key monitor for this browser.
        func monitor() -> FlayerWindowController {
            session.driveBrowser = state
            return RoomPageStage.monitor(for: session, page: .drives)
        }

        func close() {
            session.controller.library.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func entry(_ name: String, _ kind: NetworkShareEntry.Kind) -> NetworkShareEntry {
        NetworkShareEntry(url: Self.root.appendingPathComponent(name), name: name, kind: kind, size: kind == .folder ? nil : 1200, modified: nil)
    }

    // MARK: Keys

    /// Two folders and five files in a grid of three: one order, and the arrows know nothing of kinds.
    @Test func theArrowsGoThroughFoldersAndFilesByOneRule() {
        func move(_ index: Int, _ arrow: DriveKeyboard.Arrow, count: Int = 7, columns: Int = 3) -> Int? {
            DriveKeyboard.move(from: index, count: count, columns: columns, arrow: arrow)
        }
        #expect(move(0, .right) == 1 && move(1, .right) == 2 && move(2, .left) == 1, "from the last folder to the first file beside it")
        #expect(move(0, .left) == nil && move(6, .right) == nil)
        for tile in 0...2 { #expect(move(tile, .up) == nil, "nothing is above the first row") }
        #expect(move(0, .down) == 3 && move(1, .down) == 4 && move(3, .up) == 0 && move(4, .up) == 1, "straight down from a folder to a file, and back")
        #expect(move(6, .down) == nil && move(6, .up) == 3)
        #expect(move(9, .down) == nil)
        // The list is a grid of one column.
        #expect(move(0, .down, columns: 1) == 1 && move(2, .up, columns: 1) == 1 && move(0, .up, columns: 1) == nil && move(6, .down, columns: 1) == nil)
    }

    // MARK: Grid and list

    /// Two folders and nothing else: the grid stands them side by side, the list one under the other. In both the words of the page stay.
    private func expect(_ layout: DriveBrowserLayout, _ stage: RoomPageStage, _ folders: [NetworkShareEntry], _ why: String) async {
        func frame(_ index: Int) -> CGRect { stage.frames["drive.folder." + folders[index].name] ?? .zero }
        let stands = await stage.until {
            let first = frame(0), second = frame(1)
            switch layout {
            case .grid: return first.width > 0 && abs(first.minY - second.minY) <= 0.5 && second.minX >= first.maxX
            case .list: return first.width > 0 && abs(first.minX - second.minX) <= 0.5 && second.minY >= first.maxY - 0.5
            }
        }
        #expect(stands, "\(why): \(layout), \(frame(0)) \(frame(1))")
        // The layout that goes fades out. One that comes back before it is gone never left its place, and reports none.
        let isStill = (try? await stage.standsStill()) == true
        #expect(isStill, "\(why): \(layout), the fade never ends")
    }

    @Test func aFolderOfNothingButFoldersChangesWithTheLayout() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let folders = [entry("时轨之门", .folder), entry("星环战记", .folder)] // l10n-ignore
        seed(rig, folders)
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        await expect(.grid, stage, folders, "as it opens")
        rig.preferences.value.driveBrowserLayout = .list
        await expect(.list, stage, folders, "set")
        rig.preferences.value.driveBrowserLayout = .grid
        await expect(.grid, stage, folders, "set back")
    }

    /// The owner's complaint: he pressed the two signs and nothing happened. Real clicks, on both halves, both ways, twice.
    @Test func aClickOnEitherHalfOfTheSwitchChangesAFolderOfNothingButFolders() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let folders = [entry("时轨之门", .folder), entry("星环战记", .folder)] // l10n-ignore
        seed(rig, folders)
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        await expect(.grid, stage, folders, "as it opens")
        for layout in [DriveBrowserLayout.list, .grid, .list, .grid] {
            // At the outer edges, where the glass begins: the whole half takes the click.
            let half = try #require(stage.frames["room.switch." + (layout == .grid ? "0" : "1")])
            try await stage.click(at: CGPoint(x: layout == .grid ? half.minX + 2 : half.maxX - 2, y: half.midY))
            #expect(rig.preferences.value.driveBrowserLayout == layout, "the click did not reach \(layout)")
            await expect(layout, stage, folders, "clicked")
        }
    }

    /// Where the switch stands, it stands: in a source, a folder, an empty one, one that loads, one that failed and one filtered to nothing.
    @Test func theSwitchDoesNotMoveFromLevelToLevel() async throws {
        for size in [Self.size, CGSize(width: 640, height: 560), CGSize(width: 520, height: 700)] {
            let rig = try Rig()
            defer { rig.close() }
            seed(rig, [entry("时轨之门", .folder)]) // l10n-ignore
            let width = RoomLayout.frame(windowSize: size).contentWidth
            let stage = await RoomPageStage(rig.page(size: size), size: CGSize(width: width, height: size.height))
            defer { stage.close() }
            let place = try #require(stage.frames["drive.header.layout"])
            #expect(place.size == CGSize(width: 74, height: 30) && place.maxX <= width - 16 + 0.5, "\(size): \(place)")
            let path: [NASBrowserState.Crumb] = [.init(title: "volume", target: .folder(Self.root)), .init(title: "时轨之门", target: .folder(Self.root.appendingPathComponent("a")))] // l10n-ignore
            let levels: [(String, () -> Void)] = [
                ("a folder", { rig.state.seedForSnapshot(selection: .volume(Self.root), path: path, files: [entry("星环战记", .folder)]) }), // l10n-ignore
                ("an empty one", { rig.state.seedForSnapshot(selection: .volume(Self.root), path: path) }),
                ("one that loads", { rig.state.seedForSnapshot(selection: .volume(Self.root), path: path, phase: .skeleton, loading: true) }),
                ("one that failed", { rig.state.seedForSnapshot(selection: .volume(Self.root), path: path, error: "no") }),
                ("filtered to nothing", { rig.state.seedForSnapshot(selection: .volume(Self.root), path: path, files: [entry("星环战记", .folder)], filter: "zz") }) // l10n-ignore
            ]
            for (name, go) in levels {
                stage.forget()
                go()
                #expect(try await stage.standsStill(), "\(size), \(name)")
                // A place that did not change is not reported again.
                #expect(stage.frames["drive.header.layout"].map { abs($0.minX - place.minX) <= 0.5 && abs($0.minY - place.minY) <= 0.5 } ?? true, "\(size), \(name): \(String(describing: stage.frames["drive.header.layout"]))")
                let other: DriveBrowserLayout = rig.preferences.value.driveBrowserLayout == .grid ? .list : .grid
                try await stage.click(at: CGPoint(x: other == .grid ? place.minX + 18 : place.maxX - 18, y: place.midY))
                #expect(rig.preferences.value.driveBrowserLayout == other, "\(size), \(name): the switch is there and works")
            }
        }
    }

    @Test func theOpenFilterOfANarrowWindowLeavesRoomForItselfAndTheSwitch() async throws {
        for (width, scale) in [(CGFloat(520), CGFloat(1)), (520, FlayerTextSize.largest.scale), (640, 1), (640, FlayerTextSize.largest.scale)] {
            let rig = try Rig()
            defer { rig.close() }
            rig.state.seedForSnapshot(selection: .volume(Self.root), path: [.init(title: "按地区整理的收藏与全部花絮的备份磁盘", target: .folder(Self.root)), .init(title: "时轨之门", target: .folder(Self.root.appendingPathComponent("a")))], // l10n-ignore
                                      files: [entry("星环战记", .folder)]) // l10n-ignore
            let size = CGSize(width: width, height: 700)
            let stage = await RoomPageStage(rig.page(size: size), size: size, textScale: scale)
            defer { stage.close() }
            let place = try #require(stage.frames["drive.header.layout"])
            rig.state.isFilterFieldOpen = true
            #expect(await stage.until { stage.frames["drive.header.filter"] != nil })
            let field = try #require(stage.frames["drive.header.filter"]), back = try #require(stage.frames["drive.header.back"]), after = try #require(stage.frames["drive.header.layout"])
            #expect(field.width >= 140 && back.maxX <= field.minX && field.maxX <= after.minX, "\(width) at \(scale): \(back) \(field) \(after)")
            #expect(abs(after.minX - place.minX) <= 0.5 && abs(after.midY - place.midY) <= 0.5, "\(width) at \(scale): \(place) \(after)")
        }
    }

    /// The chosen half is white with a dark sign, the other one is not: nobody has to compare two greys.
    @Test func theChosenHalfOfTheSwitchIsPlainlyAnother() async throws {
        let rig = try Rig()
        defer { rig.close() }
        seed(rig, [entry("时轨之门", .folder)]) // l10n-ignore
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page().background(Color.black), size: Self.column)
        defer { stage.close() }
        func light() throws -> [CGFloat] {
            let picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
            return try (0...1).map { index in
                let half = try #require(stage.frames["room.switch.\(index)"])
                // Beside the sign, inside the capsule.
                let colour = try #require(picture.colorAt(x: Int((half.midX - (index == 0 ? 8 : 12)) * scale), y: Int(half.midY * scale))?.usingColorSpace(.sRGB))
                return (0.2126 * colour.redComponent + 0.7152 * colour.greenComponent + 0.0722 * colour.blueComponent) * colour.alphaComponent
            }
        }
        #expect(await stage.until { stage.frames["room.switch.1"] != nil })
        let grid = try light()
        rig.preferences.value.driveBrowserLayout = .list
        #expect(try await stage.standsStill())
        let list = try light()
        #expect(grid[0] > 0.85 && grid[1] < 0.5 && list[1] > 0.85 && list[0] < 0.5, "\(grid) \(list)")
    }

    @Test func theArrowsChooseInTheSwitchAndStopAtItsEnds() {
        let values = [DriveBrowserLayout.grid, .list]
        #expect(RoomLayoutSwitch.next(from: .grid, step: 1, in: values) == .list && RoomLayoutSwitch.next(from: .list, step: -1, in: values) == .grid)
        #expect(RoomLayoutSwitch.next(from: .grid, step: -1, in: values) == nil && RoomLayoutSwitch.next(from: .list, step: 1, in: values) == nil)
    }

    /// While one layout fades into the other both are on screen; the one that goes must not take the pictures of the one that comes.
    @Test func thePicturesAndThePlacesOutliveAChangeOfTheLayout() async throws {
        let sight = DriveSight()
        sight.came("a"); sight.came("a")
        #expect(!sight.left("a") && sight.left("a"))

        let rig = try Rig()
        defer { rig.close() }
        let files = [entry("时轨之门", .folder), entry("晴空物语.mkv", .media)] // l10n-ignore
        seed(rig, files, pictures: [files[0].url: still])
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        for layout in [DriveBrowserLayout.list, .grid, .list] {
            rig.preferences.value.driveBrowserLayout = layout
            // Nothing is to be lost when the layout that goes leaves: longer than its fade.
            try await Task.sleep(for: .milliseconds(600))
            await stage.settle()
            #expect(rig.state.visibleEntryIDs == Set(files.map(\.id)), "\(layout): \(rig.state.visibleEntryIDs.count)")
        }
    }

    /// Pictures that were really asked for, unlike seeded ones, are dropped when their item leaves.
    private struct Asked {
        let rig: Rig
        let lookup = FakeDriveOnlineLookup(), pictures = FakeDrivePictureService()
        let folder: NetworkShareEntry, video: NetworkShareEntry

        @MainActor init() throws {
            func entry(_ name: String, _ kind: NetworkShareEntry.Kind) -> NetworkShareEntry {
                NetworkShareEntry(url: DriveRoomTests.root.appendingPathComponent(name), name: name, kind: kind, size: kind == .folder ? nil : 1200, modified: nil)
            }
            folder = entry("Deep Sea (2023)", .folder); video = entry("Harbor.mkv", .media)
            let query = try #require(DriveFolderLookupRule.query(forFolderName: folder.name, parents: []))
            lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023, overview: nil, poster: nil,
                                                        backdrop: DriveArtworkRef(provider: "tmdb", id: "backdrop:/deepsea.jpg"), hasEpisodeStills: false)), for: query)
            rig = try Rig(services: .fakes(pictures: pictures, lookup: lookup))
            rig.state.lookupPolicy = { DrivePicturePolicy(persistHistory: true, onlineMatching: true) }
            rig.state.seedForSnapshot(selection: .volume(DriveRoomTests.root), path: [.init(title: "volume", target: .folder(DriveRoomTests.root))], files: [folder, video])
            let model = try #require(rig.state.pictureModel(for: video, order: 1))
            pictures.script(.picture(DriveFakePictures.picture(.driveFrame, seed: "harbor", width: 1600, height: 900)), for: model.request.identity)
        }

        @MainActor var images: [NSImage?] { [rig.state.folderPictureModel(for: folder)?.image, rig.state.pictureModel(for: video, order: 1)?.image] }
    }

    @Test func theLayoutThatGoesTakesNoPictureFromTheOneThatComes() async throws {
        let asked = try Asked(), rig = asked.rig
        defer { rig.close() }
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { asked.images.allSatisfy { $0 != nil } }, "\(asked.images)")
        for layout in [DriveBrowserLayout.list, .grid] {
            rig.preferences.value.driveBrowserLayout = layout
            // No picture is to be dropped when the layout that goes leaves: longer than its fade.
            try await Task.sleep(for: .milliseconds(900))
            await stage.settle()
            #expect(asked.images.allSatisfy { $0 != nil }, "\(layout): \(asked.images)")
        }
        #expect(asked.lookup.sentQueries.count == 1 && asked.lookup.fetchedImages.count == 1 && asked.pictures.requests.count == 1, "nothing is asked for twice")
    }

    /// One tile fills the narrowest window with the largest text: its picture is as sharp as the others.
    @Test func aPictureIsDecodedForTheTileItIsIn() async throws {
        for (width, scale, pixels) in [(CGFloat(520), FlayerTextSize.largest.scale, 1_184), (1180, 1, 560)] {
            let asked = try Asked(), rig = asked.rig
            defer { rig.close() }
            // From the list: the grid finds pictures that were decoded for the small ones.
            rig.preferences.value.driveBrowserLayout = .list
            let size = CGSize(width: width, height: 760)
            let stage = await RoomPageStage(rig.page(size: size), size: CGSize(width: RoomLayout.frame(windowSize: size).contentWidth, height: 760), textScale: scale)
            defer { stage.close() }
            #expect(await stage.until { asked.images.allSatisfy { $0 != nil } })
            #expect(asked.images[1]?.size.width == 560)
            rig.preferences.value.driveBrowserLayout = .grid
            #expect(await stage.until { asked.images[1]?.size.width == CGFloat(pixels) }, "\(width) at \(scale): \(String(describing: asked.images[1]?.size))")
            #expect(asked.images[0] != nil && asked.pictures.requests.count == 1 && asked.lookup.sentQueries.count == 1)
        }
    }

    // MARK: The keyboard while the layout changes

    /// Stands on the seventh of sixty folders.
    private func standing(_ layout: DriveBrowserLayout, _ body: (Rig, RoomPageStage, [NetworkShareEntry]) async throws -> Void) async throws {
        let rig = try Rig()
        defer { rig.close() }
        let files = (0..<60).map { entry(String(format: "f%02d", $0), .folder) }
        seed(rig, files)
        rig.preferences.value.driveBrowserLayout = layout
        let stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        rig.session.ui.keyboardFocus.setKeyboardNavigating(true)
        rig.state.setFocusedID(files[6].id)
        rig.state.requestInitialItemFocus()
        #expect(await stage.until { rig.state.hasKeyboardItemFocus && rig.state.focusedID == files[6].id })
        try await body(rig, stage, files)
        await rig.session.controller.shutdown()
    }

    @Test func whoGoesToTheFilterRightAfterChangingTheLayoutStaysThere() async throws {
        for (from, to) in [(DriveBrowserLayout.grid, DriveBrowserLayout.list), (.list, .grid)] {
            try await standing(from) { rig, stage, _ in
                rig.preferences.value.driveBrowserLayout = to
                await stage.settle(2)
                try await stage.press("f", code: 3, modifiers: [.command, .option])
                #expect(await stage.until { stage.window.firstResponder is NSTextView }, "\(to): the filter has the keyboard")
                // Longer than the page goes on asking.
                for _ in 0..<10 {
                    try await Task.sleep(for: .milliseconds(90))
                    await stage.settle(2)
                    #expect(stage.window.firstResponder is NSTextView && !rig.state.hasKeyboardItemFocus, "\(to)")
                }
            }
        }
    }

    @Test func anArrowRightAfterChangingTheLayoutLeadsToTheNeighbour() async throws {
        for (from, to, key, code) in [(DriveBrowserLayout.grid, DriveBrowserLayout.list, "\u{F701}", UInt16(125)), (.list, .grid, "\u{F703}", 124)] {
            try await standing(from) { rig, stage, files in
                rig.preferences.value.driveBrowserLayout = to
                await stage.settle(2)
                // The moment its new tile has the keyboard; the page goes on asking for a while after that.
                #expect(await stage.until { rig.state.hasKeyboardItemFocus })
                try await stage.press(key, code: code)
                try await Task.sleep(for: .milliseconds(1000))
                await stage.settle()
                #expect(rig.state.focusedID == files[7].id && rig.state.hasKeyboardItemFocus, "\(to): \(String(describing: rig.state.focusedID?.lastPathComponent))")
            }
        }
    }

    /// The switch is one stop: the arrows choose in it, and it keeps the keyboard.
    @Test func theKeysChooseInTheSwitchAndItKeepsThem() async throws {
        let rig = try Rig()
        defer { rig.close() }
        seed(rig, [entry("时轨之门", .folder), entry("星环战记", .folder)]) // l10n-ignore
        rig.preferences.value.driveBrowserLayout = .grid
        let focus = rig.session.ui.keyboardFocus, stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        // Backwards from the end of the page: forwards the filter comes first, and the key loop of a test does not lead out of a field.
        // Right may lead into the listing from another stop, so each is tried from the start.
        for stop in 1...12 where rig.preferences.value.driveBrowserLayout == .grid {
            stage.window.makeFirstResponder(nil)
            await stage.settle()
            for _ in 0..<stop { try await stage.tab(back: true) }
            guard focus.owners.count == 1, !rig.state.hasKeyboardItemFocus else { continue }
            try await stage.press("\u{F703}", code: 124)
        }
        try #require(rig.preferences.value.driveBrowserLayout == .list, "Tab leads to the switch, and Right chooses the list")
        let owners = focus.owners
        #expect(owners.count == 1 && !rig.state.hasKeyboardItemFocus)
        for (key, code, wanted) in [("\u{F702}", UInt16(123), DriveBrowserLayout.grid), ("\u{F703}", 124, .list), ("\u{F702}", 123, .grid)] {
            try await stage.press(key, code: code)
            #expect(rig.preferences.value.driveBrowserLayout == wanted)
            // Nothing is to take the keyboard: longer than the page goes on asking.
            try await Task.sleep(for: .milliseconds(900))
            await stage.settle()
            #expect(focus.owners == owners && !rig.state.hasKeyboardItemFocus, "\(wanted): the switch still has the keyboard")
        }
        await rig.session.controller.shutdown()
    }

    /// What VoiceOver finds in it: two halves with their names, one of them chosen.
    @Test func theSwitchSaysWhichHalfIsChosen() async throws {
        let app = NSApplication.shared, read = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        // SwiftUI builds its tree only for an app that somebody reads.
        app.accessibilitySetValue(true, forAttribute: read)
        defer { app.accessibilitySetValue(false, forAttribute: read) }
        for layout in [DriveBrowserLayout.grid, .list] {
            let choices = [RoomLayoutChoice(value: DriveBrowserLayout.grid, title: "Grid", symbol: "square.grid.2x2.fill"), RoomLayoutChoice(value: .list, title: "List", symbol: "list.bullet")]
            let stage = await RoomPageStage(RoomLayoutSwitch(selection: .constant(layout), choices: choices, label: "Layout"), size: CGSize(width: 74, height: 30))
            defer { stage.close() }
            func ask(_ object: NSObject, _ name: String) -> Any? {
                object.responds(to: Selector((name))) ? object.perform(Selector((name)))?.takeUnretainedValue() : nil
            }
            var found: [String: Bool] = [:], labels: [String] = []
            func visit(_ object: NSObject, _ depth: Int) {
                guard depth < 30 else { return }
                if let label = ask(object, "accessibilityLabel") as? String, !label.isEmpty {
                    labels.append(label)
                    if label == "Grid" || label == "List" { found[label] = (object as? NSAccessibilityProtocol)?.isAccessibilitySelected() ?? (object.value(forKey: "accessibilitySelected") as? Bool) }
                }
                for child in ask(object, "accessibilityChildren") as? NSArray ?? [] { if let child = child as? NSObject { visit(child, depth + 1) } }
            }
            for _ in 0..<400 where (stage.host.accessibilityChildren() ?? []).isEmpty { try? await Task.sleep(for: .milliseconds(25)) }
            visit(stage.host, 0)
            #expect(found == ["Grid": layout == .grid, "List": layout == .list], "\(layout): \(found) \(labels)")
            #expect(labels.contains("Layout"), "\(labels)")
        }
    }

    // MARK: What a tile, a row and the bar say

    /// White words on the brightest picture: the bar brings its own dark ground on the page.
    @Test func theSelectionBarIsReadOnAWhitePicture() async throws {
        let bar = DriveSelectionBar(count: 3, historyOn: true, markWatched: {}, markUnwatched: {}, play: {}, cancel: {})
        let size = CGSize(width: 900, height: 80)
        let stage = await RoomPageStage(bar.frame(width: size.width, height: size.height).background(Color.white), size: size)
        defer { stage.close() }
        let plate = try #require(stage.frames["drive.selection.bar"]), picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / size.width
        #expect(plate.height == 44 && plate.width < size.width)
        // Above and below the words, along the whole straight part of the bar.
        for x in stride(from: plate.minX + 22, to: plate.maxX - 22, by: 9) {
            for y in [plate.minY + 3, plate.maxY - 3] {
                let colour = try #require(picture.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
                #expect(DriveGeneratedGround.whiteContrast(over: colour) >= 4.5, "\(x) \(y): \(colour)")
            }
        }
    }

    /// Season 0 is 特别篇: a list row has no room for the word, and "0" would say nothing to anybody. Its picture is as it is.
    @Test func aListRowOfTheSpecialsHasNoNumberAndNoShadow() throws {
        let white = NSImage(size: NSSize(width: 160, height: 90), flipped: false) { NSColor.white.setFill(); $0.fill(); return true }
        func drawn(_ season: Int?, compact: Bool) throws -> Data {
            let face = DriveFolderFace(name: "Sky Tale", image: white, season: season, compact: compact).frame(width: 160, height: 90).flayerFamilyRoot(.room)
            // Into a plain bitmap: in the first moments of a program two `cgImage`s of one and the same view may differ in the last bit.
            let renderer = ImageRenderer(content: face), space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            var made: CGImage?
            renderer.render(rasterizationScale: 1) { size, draw in
                guard let context = CGContext(data: nil, width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                draw(context)
                made = context.makeImage()
            }
            let picture = try #require(made)
            return try #require(NSBitmapImageRep(cgImage: picture).tiffRepresentation)
        }
        try #expect(drawn(0, compact: true) == drawn(nil, compact: true))
        try #expect(drawn(2, compact: true) != drawn(nil, compact: true), "another season has its number")
        try #expect(drawn(0, compact: false) != drawn(nil, compact: false), "a tile has the mark, and it says the word:")
        #expect(!TitleDetailText.season(0).contains("0"))
    }

    /// 520 pt and the largest text, in every language: what gives way in the second line of a row is never its state.
    @Test func theStateOfAVideoIsNeverCutFromItsRow() async throws {
        let videos = ["a.mkv", "b.mkv", "c.mkv"].map { NetworkShareEntry(url: Self.root.appendingPathComponent($0), name: $0, kind: .media, size: 389_000_000, modified: Date(timeIntervalSince1970: 1_700_000_000)) }
        let watch = [videos[0].url.path: DriveWatchState(watched: true, duration: 1_440), videos[1].url.path: DriveWatchState(position: 860, duration: 1_440), videos[2].url.path: DriveWatchState(duration: 1_440)]
        let scale = FlayerTextSize.largest.scale, font = FlayerFit.nsFont(.cardCaption, scale: scale)
        for language in FlayerL10n.Language.allCases {
            for noData in [false, true] {
                try await FlayerL10n.$override.withValue(language) {
                    for video in videos {
                        let item = DriveItemData.make(entry: video, episode: nil, episodeTitle: nil, watch: watch[video.url.path], folder: nil)
                        let row = DriveListRowBody(item: item, state: noData ? .noData : .generated(.frameReadingOff), image: nil, context: DriveItemContext(narrow: true, hoveredOverride: false))
                        // The window less its margins, and the light that begins before the text.
                        let stage = await RoomPageStage(row.fixedSize(horizontal: false, vertical: true), size: CGSize(width: 520 - 48 + RoomMetrics.beamLead, height: 140), textScale: scale)
                        defer { stage.close() }
                        let status = DriveListRowBody.statusText(item), words = row.secondLine(statusJoins: true)
                        let line = try #require(stage.frames[noData ? "drive.list.noData" : "drive.list.facts." + video.name])
                        #expect(words.hasPrefix(status) && words.count > status.count, "\(language): \(words)")
                        #expect(line.width >= FlayerFit.textWidth(status + " …", font: font), "\(language): \(line) for \(status)")
                        if noData { #expect(line.height > font.pointSize * 2, "\(language): the warning has two lines: \(line)") }
                    }
                }
            }
        }
    }

    /// Under the pointer the picture grows, and the ring of the keyboard stays outside it.
    @Test func theRingStaysOutsideAPictureThatIsLifted() async throws {
        let item = DriveItemData.make(entry: entry("f", .folder), episode: nil, episodeTitle: nil, watch: nil, folder: nil), size = CGSize(width: 480, height: 330)
        let red = NSImage(size: NSSize(width: 160, height: 90), flipped: false) { NSColor(srgbRed: 0.8, green: 0, blue: 0, alpha: 1).setFill(); $0.fill(); return true }
        for lifted in [false, true] {
            let tile = DriveGridTileBody(item: item, state: nil, image: red, context: DriveItemContext(isFocused: true))
                .environment(\.flayerHoverOverride, lifted).environment(\.flayerKeyboardFocus, nil)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: false))
                .padding(20).background(Color.black)
            let stage = await RoomPageStage(tile, size: CGSize(width: size.width + 40, height: size.height + 40))
            defer { stage.close() }
            #expect(try await stage.standsStill(), "lifted \(lifted)")
            let picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width, y = Int((24 + 472 * 9 / 32) * scale)
            var ring = 0, inside = false
            for x in 0..<Int(60 * scale) {
                let colour = try #require(picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                if colour.redComponent > 0.6, colour.greenComponent < 0.3 { inside = true }
                if colour.greenComponent > 0.8 { ring += 1; #expect(!inside, "lifted \(lifted): the ring runs over the picture at \(x)") }
            }
            #expect(ring >= Int(scale) && inside, "lifted \(lifted): \(ring)")
        }
    }

    /// Every row of the blocks stands where the row of pictures will stand.
    @Test func nothingMovesWhenTheListingReplacesItsBlocks() async throws {
        let files = (0..<8).map { entry("时轨之门\($0)", .folder) } // l10n-ignore
        for scale in [1, FlayerTextSize.largest.scale] {
            for layout in [DriveBrowserLayout.grid, .list] {
                let rig = try Rig()
                defer { rig.close() }
                rig.preferences.value.driveBrowserLayout = layout
                rig.state.seedForSnapshot(selection: .volume(Self.root), path: [.init(title: "volume", target: .folder(Self.root))], phase: .skeleton, loading: true)
                let size = CGSize(width: 1180, height: 1400)
                let stage = await RoomPageStage(rig.page(size: size), size: CGSize(width: Self.column.width, height: size.height), textScale: scale)
                defer { stage.close() }
                #expect(await stage.until { stage.frames["drive.skeleton.4.picture"] != nil })
                func blocks() -> [CGFloat] { (0..<5).map { stage.frames["drive.skeleton.\($0).picture"]?.minY ?? 0 } }
                let before = blocks()
                seed(rig, files)
                #expect(await stage.until { stage.frames["drive.item." + files[4].name] != nil })
                let after = (0..<5).map { stage.frames["drive.item." + files[$0].name]?.minY ?? 0 }
                let first = after[0] - before[0]
                #expect(zip(before, after).allSatisfy { abs($1 - $0 - first) <= 0.5 }, "\(layout) at \(scale): \(before) \(after)")
            }
        }
    }

    /// Whoever stands on an item stands on it in the other layout as well.
    @Test func theKeyboardStaysOnItsItemWhenTheLayoutChanges() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let files = (0..<60).map { entry(String(format: "f%02d", $0), .folder) }
        seed(rig, files)
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        rig.state.requestInitialItemFocus()
        #expect(await stage.until { rig.state.hasKeyboardItemFocus })
        for _ in 0..<5 { try await stage.press("\u{F701}", code: 125) }
        let there = try #require(rig.state.focusedID)
        try #require(there != files[0].id)
        for layout in [DriveBrowserLayout.list, .grid] {
            rig.preferences.value.driveBrowserLayout = layout
            // The keyboard is not to be lost: longer than the page goes on asking.
            try await Task.sleep(for: .milliseconds(1000))
            await stage.settle()
            #expect(rig.state.focusedID == there && rig.state.hasKeyboardItemFocus, "\(layout): \(String(describing: rig.state.focusedID))")
            let name = try #require(files.first { $0.id == there }).name, place = try #require(stage.frames["drive.item." + name])
            #expect(place.minY >= 0 && place.maxY <= Self.column.height, "\(layout): \(place)")
        }
    }

    /// 2 400 entries, folders among them: only what is in sight is built, as tiles and as rows.
    @Test func aLongListingBuildsOnlyWhatIsInSight() async throws {
        for layout in [DriveBrowserLayout.grid, .list] {
            let rig = try Rig()
            defer { rig.close() }
            seed(rig, (0..<1200).map { entry(String(format: "a%04d", $0), .folder) } + (0..<1200).map { entry(String(format: "b%04d.mkv", $0), .media) })
            rig.preferences.value.driveBrowserLayout = layout
            let stage = await RoomPageStage(rig.page(), size: Self.column)
            defer { stage.close() }
            #expect(await stage.until { !rig.state.visibleEntryIDs.isEmpty })
            #expect(rig.state.visibleEntryIDs.count < 80, "\(layout): \(rig.state.visibleEntryIDs.count)")
        }
    }

    /// One ring, on the tile that has the keyboard.
    @Test func onlyTheTileWithTheKeyboardHasARing() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let folders = [entry("时轨之门", .folder), entry("星环战记", .folder)] // l10n-ignore
        seed(rig, folders)
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        /// The most light just outside the left edge of each picture, where the ring runs and nothing else is drawn.
        @MainActor func rings() throws -> [CGFloat] {
            let picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
            return try folders.map { folder in
                let tile = try #require(stage.frames["drive.folder." + folder.name])
                return (0..<16).map { step in
                    picture.colorAt(x: Int((tile.minX + CGFloat(step) / 4) * scale), y: Int((tile.minY + 60) * scale))?.alphaComponent ?? 0
                }.max() ?? 0
            }
        }
        @MainActor func expect(_ wanted: [Bool], _ why: String) throws {
            let light = try rings()
            #expect(light.map { $0 > 0.5 } == wanted, "\(why): \(light), \(String(describing: rig.state.focusedID)), keys \(rig.session.ui.keyboardFocus.isKeyboardNavigating)")
        }
        #expect(await stage.until { stage.frames["drive.folder." + folders[1].name] != nil })
        try expect([false, false], "nobody is there")
        rig.session.ui.keyboardFocus.setKeyboardNavigating(true)
        rig.state.requestInitialItemFocus()
        #expect(await stage.until { rig.state.hasKeyboardItemFocus })
        try expect([true, false], "on the first")
        try await stage.press("\u{F703}", code: 124)
        try expect([false, true], "on the second")
    }

    /// Two clicks in a row, the second before the first layout has gone: what stands there in the end is the grid, and nothing of the list.
    @Test func changingTheLayoutBackAtOnceLeavesOneLayout() async throws {
        let rig = try Rig()
        defer { rig.close() }
        seed(rig, [entry("时轨之门", .folder), entry("星环战记", .folder)]) // l10n-ignore
        rig.preferences.value.driveBrowserLayout = .grid
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { stage.frames["drive.folder.星环战记"] != nil }) // l10n-ignore
        let second = try #require(stage.frames["drive.folder.星环战记"]) // l10n-ignore
        func drawn() throws -> [CGFloat] {
            let picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
            return stride(from: 230, to: 560, by: 11).flatMap { y in
                stride(from: 20, to: Int(second.maxX), by: 23).map { x in picture.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.alphaComponent ?? 0 }
            }
        }
        let before = try drawn()
        rig.preferences.value.driveBrowserLayout = .list
        await stage.settle(2)
        rig.preferences.value.driveBrowserLayout = .grid
        #expect(try await stage.standsStill())
        let after = try drawn()
        #expect(zip(before, after).allSatisfy { abs($0 - $1) < 0.02 })
        #expect(rig.state.visibleEntryIDs.count == 2)
    }

    /// The pictures of a row reach the margin the switch stands on, however few of them fit.
    @Test func aRowOfTheGridReachesTheRightMargin() async throws {
        for (width, scale) in [(CGFloat(520), FlayerTextSize.largest.scale), (520, CGFloat(1)), (640, 1), (740, 1)] {
            let rig = try Rig()
            defer { rig.close() }
            seed(rig, (0..<12).map { entry("f\($0)", .folder) })
            rig.preferences.value.driveBrowserLayout = .grid
            let size = CGSize(width: width, height: 700)
            let stage = await RoomPageStage(rig.page(size: size), size: size, textScale: scale)
            defer { stage.close() }
            #expect(await stage.until { stage.frames["drive.folder.f0"] != nil })
            let right = stage.frames.filter { $0.key.hasPrefix("drive.folder.") }.values.map(\.maxX).max() ?? 0, place = try #require(stage.frames["drive.header.layout"])
            #expect(abs(right - FlayerSpace.xs - place.maxX) <= 1, "\(width) at \(scale): \(right) \(place)")
        }
    }

    // MARK: The path

    /// Whatever the names, the language and the width: the line is no wider than its place, and it ends with the folder that is open.
    @Test func thePathAlwaysFitsAndEndsWithTheOpenFolder() {
        let short = ["NAS", "A", "B", "C", "D", "E"], long = ["Home WebDAV"] + (1...5).map { "雾港的回声 全部版本、花絮与原声 第 \($0) 部分 1080p" } // l10n-ignore
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                for names in [short, long, [short[0], long[1]], [long[1]], [short[0], long[1], long[2]]] {
                    let items = DriveCrumbs.items(rootTitle: FL("NAS 与媒体库"), path: names, compact: false)
                    for (window, scale) in [(CGFloat(520), CGFloat(1)), (520, FlayerTextSize.largest.scale), (700, 1), (1180, 1), (1180, FlayerTextSize.largest.scale)] {
                        let frame = RoomLayout.frame(windowSize: CGSize(width: window, height: 700)), room = frame.contentWidth - 2 * frame.lead
                        let line = DrivePathLine.fitted(items, width: room, style: .roomButton, textScale: scale)
                        let total = line.reduce(0) { $0 + $1.width } + CGFloat(line.count - 1) * (RoomMetrics.pathSign + 2 * DrivePathLine.gap)
                        #expect(total <= room + 0.01, "\(language) \(names) in \(room): \(total)")
                        #expect(line.last?.item == items.last && line.last.map { $0.width > 0 } == true, "\(language) \(names)")
                        // No level is lost: what is not in the line is in the menu, in order.
                        #expect(line.flatMap { $0.hidden.isEmpty ? [$0.item] : $0.hidden } == items, "\(language) \(names)")
                    }
                }
            }
        }
    }

    @Test func thePathGivesWayInItsOrder() {
        let items = DriveCrumbs.items(rootTitle: "R", path: ["A", "B", "C", "D"], compact: false)
        func line(_ width: CGFloat, _ items: [DriveCrumbs.Item] = items, long: String = "") -> [String] {
            DriveCrumbs.fit(items, width: width, separator: 10, fold: 20) { $0 == long ? 300 : 100 }.map { ($0.item.title ?? "…") + ($0.isShortened ? "~\(Int($0.width))" : "") }
        }
        #expect(line(540) == ["R", "A", "B", "C", "D"])
        #expect(line(539) == ["R", "…", "B", "C", "D"], "the middle goes first, from the left")
        #expect(line(400) == ["R", "…", "C", "D"])
        #expect(line(300) == ["…", "C", "D"], "then the root")
        #expect(line(230) == ["…", "C~90", "D"], "then the folder above is shorter")
        #expect(line(208) == ["…", "C~72", "D~96"], "and the open one")
        #expect(line(200) == ["…", "D"], "at last it is alone")
        #expect(line(90) == ["…", "D~60"])
        let two = DriveCrumbs.items(rootTitle: "R", path: ["A"], compact: false)
        #expect(line(200, two) == ["R~90", "A"] && line(300, two, long: "A") == ["R~72", "A~218"], "two levels have nothing to fold")
        #expect(line(50, DriveCrumbs.items(rootTitle: "R", path: [], compact: false)) == ["R~50"])
        #expect(DriveCrumbs.fit([], width: 100, fold: 20) { _ in 1 }.isEmpty)
    }

    @Test func noLevelOfThePathLeavesTheNarrowestWindow() async throws {
        for scale in [1, FlayerTextSize.largest.scale] {
            let rig = try Rig()
            defer { rig.close() }
            var folder = Self.root, path = [NASBrowserState.Crumb(title: "volume", target: .folder(Self.root))]
            for level in 1...5 {
                folder.appendPathComponent("\(level)")
                path.append(.init(title: "雾港的回声 全部版本与花絮 \(level)", target: .folder(folder))) // l10n-ignore
            }
            rig.state.seedForSnapshot(selection: .volume(Self.root), path: path, files: [entry("星环战记", .folder)]) // l10n-ignore
            let size = CGSize(width: 520, height: 700), lead = RoomLayout.frame(windowSize: size).lead
            let stage = await RoomPageStage(rig.page(size: size), size: size, textScale: scale)
            defer { stage.close() }
            let parts = stage.frames.filter { $0.key.hasPrefix("drive.path.") }
            #expect(parts.count >= 2 && parts.values.allSatisfy { $0.minX >= lead - 0.5 && $0.maxX <= size.width - lead + 0.5 }, "\(scale): \(parts)")
            let back = try #require(stage.frames["drive.header.back"]), line = try #require(stage.frames["drive.header.breadcrumb"])
            #expect(line.minY >= back.maxY, "the path has a row of its own")
        }
    }

    // MARK: Sources

    @Test func aSourceIsAPictureThatOpensAndTheHeadHasTheAddMenu() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.state.seedForSnapshot(selection: nil, volumes: [Self.root])
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        let key = try #require(stage.frames.keys.first { $0.hasPrefix("drive.source.") })
        let line = try #require(stage.frames[key]), add = try #require(stage.frames["drive.header.add"])
        #expect(abs(line.minX - 32) <= 1 && line.width >= RoomMetrics.sourceTileWidth && line.minY > add.maxY && add.maxX <= Self.column.width - 32 + 1, "\(line) \(add)")
        #expect(rig.state.isRoot)
        _ = try stage.picture()
        try await stage.click(key)
        #expect(await stage.until { !rig.state.isRoot })
        #expect(rig.state.selection == .volume(Self.root))
    }

    // MARK: The ground

    @Test func aFolderThePointerRestsOnPutsItsPictureOnTheGroundAndLeavingInTimeDoesNot() async throws {
        let place = RoomDwell()
        var shown: [String] = []
        place.rest(on: "a", after: 0.02) { shown.append("a") }
        place.leave("a")
        place.rest(on: "b", after: 0.02) { shown.append("b") }
        for _ in 0..<100 where shown.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shown == ["b"])

        let image = NSImage(size: NSSize(width: 320, height: 180))
        let first = DriveGround(id: Self.root.appendingPathComponent("a"), image: image), second = DriveGround(id: Self.root.appendingPathComponent("b"), image: image)
        #expect(first.subject.id != second.subject.id, "two folders are two subjects, even with one picture")
        #expect(first.subject.source == .pictures(still: image, poster: nil))
    }

    /// Folders and videos are one listing: in the grid tiles of one size, in the list rows of one height, the folders first.
    @Test func foldersStandBesideTheVideosInOneListingAndAKeyOpensOne() async throws {
        for layout in [DriveBrowserLayout.grid, .list] {
            let rig = try Rig()
            defer { rig.close() }
            let files = [entry("时轨之门", .folder), entry("星环战记", .folder), entry("晴空物语.mkv", .media)] // l10n-ignore
            seed(rig, files)
            rig.preferences.value.driveBrowserLayout = layout
            let model = RoomStage()
            let stage = await RoomPageStage(rig.page(model: model), size: Self.column)
            defer { stage.close() }
            #expect(await stage.until { files.allSatisfy { stage.frames["drive.item." + $0.name] != nil } })
            let places = files.compactMap { stage.frames["drive.item." + $0.name] }
            switch layout {
            case .grid:
                #expect(places.allSatisfy { abs($0.minY - places[0].minY) <= 0.5 && abs($0.width - places[0].width) <= 0.5 && abs($0.height - places[0].height) <= 0.5 }, "\(places)")
                #expect(places[1].minX >= places[0].maxX && places[2].minX >= places[1].maxX)
            case .list:
                #expect(places.allSatisfy { abs($0.height - 66) <= 0.5 && abs($0.minX - places[0].minX) <= 0.5 }, "\(places)")
                #expect(abs(places[1].minY - places[0].maxY) <= 0.5 && abs(places[2].minY - places[1].maxY) <= 0.5, "\(places)")
                #expect(places[0].width == RoomMetrics.fileListWidth, "\(places[0])")
            }
            #expect(model.focus == .soft && model.subject == .empty, "nothing is on the ground before a folder is chosen")
            #expect(stage.frames["drive.header.breadcrumb"] == nil, "at the source itself the words say where one is")
            _ = try stage.picture()
            try await stage.click("drive.folder.星环战记", count: 2) // l10n-ignore
            #expect(await stage.until { rig.state.path.count == 2 })
            #expect(rig.state.path.last?.title == "星环战记") // l10n-ignore
            #expect(await stage.until { stage.frames["drive.header.back"] != nil })
            try await stage.click("drive.header.back")
            #expect(await stage.until { rig.state.path.count == 1 })
        }
    }

    @Test func aFolderReachedWithTheKeyboardPutsItsPictureOnTheGround() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let folder = entry("时轨之门", .folder), image = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { NSColor.brown.setFill(); $0.fill(); return true } // l10n-ignore
        rig.state.seedForSnapshot(selection: .volume(Self.root), path: [.init(title: "volume", target: .folder(Self.root))], files: [folder],
                                  folderBackdrops: [folder.url: image])
        let model = RoomStage()
        let stage = await RoomPageStage(rig.page(model: model), size: Self.column)
        defer { stage.close() }
        #expect(model.subject == .empty)
        rig.state.requestInitialItemFocus()
        #expect(await stage.until { model.subject.id == "drive|" + folder.url.absoluteString })
    }

    @Test func aNarrowWindowWithLargeTextKeepsTheControlsInside() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let size = CGSize(width: 520, height: 700), child = Self.root.appendingPathComponent("a")
        rig.state.seedForSnapshot(selection: .volume(Self.root), path: [.init(title: "volume", target: .folder(Self.root)), .init(title: "时轨之门", target: .folder(child))], // l10n-ignore
                                  files: [entry("星环战记", .folder)]) // l10n-ignore
        let stage = await RoomPageStage(rig.page(size: size), size: size, textScale: FlayerTextSize.largest.scale)
        defer { stage.close() }
        let back = try #require(stage.frames["drive.header.back"]), actions = try #require(stage.frames["drive.header.actions"])
        #expect(back.minX >= 0 && back.maxX <= actions.minX && actions.maxX <= size.width, "\(back) \(actions)")
    }

    // MARK: How clear the ground is

    private func seed(_ rig: Rig, _ files: [NetworkShareEntry], pictures: [URL: NSImage] = [:]) {
        rig.state.seedForSnapshot(selection: .volume(Self.root), path: [.init(title: "volume", target: .folder(Self.root))], files: files, folderBackdrops: pictures)
    }

    /// The figures change with every picture that is read. The line that says them follows; the folder is not put together anew.
    @Test func aPictureThatWasReadChangesTheFiguresAndNotTheFolder() async throws {
        let rig = try Rig()
        defer { rig.close() }
        seed(rig, [entry("One", .folder), entry("Two", .folder)])
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        func reading(_ finished: Int, metered: Bool = false) -> DrivePictureSessionStatus {
            DrivePictureSessionStatus(driveReadsFinished: finished, driveReadsTotal: 9, bytesRead: Int64(finished) * 1_000_000, isMetered: metered)
        }
        rig.state.pictureStatusChanged(reading(1))
        #expect(try await stage.standsStill())
        let first = try stage.picture().tiffRepresentation
        var told = 0
        let ear = rig.state.objectWillChange.sink { told += 1 }
        defer { ear.cancel() }
        for finished in 2...8 { rig.state.pictureStatusChanged(reading(finished)) }
        #expect(told == 0 && rig.state.pictureStatus.driveReadsFinished == 8)
        #expect(try await stage.standsStill())
        #expect(try stage.picture().tiffRepresentation != first, "the line says the new figures")
        // What is no figure is the page's: it has a notice for it.
        rig.state.pictureStatusChanged(reading(8, metered: true))
        #expect(told == 1)
        rig.state.pictureStatusChanged(reading(9, metered: true))
        #expect(told > 1 && rig.state.showsReadingDone, "the end of the reading")
    }

    private var still: NSImage { NSImage(size: NSSize(width: 320, height: 180), flipped: false) { NSColor.brown.setFill(); $0.fill(); return true } }

    @Test func everyListingHasTheGroundOutOfFocus() async throws {
        let folder = entry("时轨之门", .folder), video = entry("晴空物语.mkv", .media) // l10n-ignore
        for (files, layout, wanted) in [([folder], DriveBrowserLayout.grid, RoomFocus.soft), ([folder], .list, .soft), ([folder, video], .grid, .soft), ([folder, video], .list, .soft), ([video], .grid, .soft)] {
            let rig = try Rig()
            defer { rig.close() }
            try await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
                rig.preferences.value.driveBrowserLayout = layout
                seed(rig, files)
                let model = RoomStage()
                let stage = await RoomPageStage(rig.page(model: model), size: Self.column)
                defer { stage.close() }
                #expect(await stage.until { model.focus == wanted }, "\(files.map(\.name)) as \(layout): \(model.focus)")
            }
        }
    }

    @Test func theGroundIsAsItWasAfterATitlePageWasClosed() async throws {
        for files in [[entry("晴空物语.mkv", .media)], [entry("时轨之门", .folder), entry("晴空物语.mkv", .media)]] { // l10n-ignore
            let rig = try Rig()
            defer { rig.close() }
            seed(rig, files)
            let model = RoomStage()
            let stage = await RoomPageStage(rig.page(model: model), size: Self.column)
            defer { stage.close() }
            #expect(await stage.until { model.focus == .soft })
            rig.state.showDetail(try #require(files.last))
            try #require(rig.state.detail != nil)
            #expect(await stage.until { model.focus == .clear }, "the title page is about its film")
            // Long enough for the page underneath to have its say, if it had one.
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle()
            #expect(model.focus == .clear)
            rig.state.closeDetail()
            #expect(await stage.until { model.focus == .soft }, "back at the listing the ground is \(model.focus)")
        }
    }

    // MARK: The band of light

    @Test func oneFolderIsLitTheOneTheKeyboardIsAt() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let first = entry("时轨之门", .folder), second = entry("星环战记", .folder) // l10n-ignore
        seed(rig, [first, second], pictures: [first.url: still])
        rig.preferences.value.driveBrowserLayout = .list
        let model = RoomStage()
        let stage = await RoomPageStage(rig.page(model: model), size: Self.column)
        defer { stage.close() }
        /// The rows whose left end, before the first letter, is lit.
        @MainActor func lit() throws -> [String] {
            let picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
            return try [first, second].filter { folder in
                let row = try #require(stage.frames["drive.folder." + folder.name])
                return (picture.colorAt(x: Int((row.minX + 6) * scale), y: Int((row.minY + 10) * scale))?.alphaComponent ?? 0) > 0.03
            }.map(\.name)
        }
        #expect(await stage.until { stage.frames["drive.folder." + second.name] != nil })
        try #expect(lit() == [])
        rig.state.requestInitialItemFocus()
        #expect(await stage.until { model.subject.id == "drive|" + first.url.absoluteString })
        try #expect(lit() == [first.name])
        try await stage.press("\u{F701}", code: 125)
        // The second folder has no picture: the first one's stays on the ground, and its line is dark all the same.
        try await Task.sleep(for: .milliseconds(500))
        await stage.settle()
        #expect(model.subject.id == "drive|" + first.url.absoluteString)
        try #expect(lit() == [second.name])
    }

    /// Everything is selected: each picture says so, and the band stays with the keyboard.
    @Test func afterSelectingEverythingOneRowIsLit() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let files = ["晴空物语.mkv", "雾港的回声.mkv", "时轨之门.mkv"].map { entry($0, .media) } // l10n-ignore
        seed(rig, files)
        rig.preferences.value.driveBrowserLayout = .list
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        #expect(await stage.until { stage.frames["drive.item." + files[2].name] != nil })
        rig.state.requestInitialItemFocus()
        #expect(await stage.until { rig.state.hasKeyboardItemFocus })
        let focused = try #require(rig.state.focusedID)
        rig.state.selectAll(in: files)
        #expect(rig.state.itemSelection.ids == Set(files.map(\.id)))
        await stage.settle()
        let picture = try stage.picture(), scale = CGFloat(picture.pixelsWide) / stage.host.bounds.width
        func light(_ row: CGRect, _ x: CGFloat, _ y: CGFloat) -> CGFloat { picture.colorAt(x: Int((row.minX + x) * scale), y: Int((row.minY + y) * scale))?.alphaComponent ?? 0 }
        let lit = try files.filter { try light(#require(stage.frames["drive.item." + $0.name]), 6, 10) > 0.03 }
        #expect(lit.map(\.id) == [focused], "\(lit.map(\.name))")
        for file in files {
            let row = try #require(stage.frames["drive.item." + file.name])
            let edge = try #require(picture.colorAt(x: Int((row.minX + RoomMetrics.beamLead + 1) * scale), y: Int(row.midY * scale))?.usingColorSpace(.sRGB))
            #expect(edge.redComponent > 0.9 && edge.greenComponent > 0.9, "the picture of \(file.name) has the outline: \(edge)")
        }
    }

    // MARK: The pointer

    @Test func thePointerRestingOnAFolderChangesTheGroundAndPassingOverItDoesNot() async throws {
        for layout in [DriveBrowserLayout.grid, .list] {
            let rig = try Rig()
            defer { rig.close() }
            let first = entry("时轨之门", .folder), second = entry("星环战记", .folder) // l10n-ignore
            seed(rig, [first, second], pictures: [first.url: still, second.url: still])
            rig.preferences.value.driveBrowserLayout = layout
            let model = RoomStage()
            let stage = await RoomPageStage(rig.page(model: model), size: Self.column)
            defer { stage.close() }
            #expect(await stage.until { stage.frames["drive.folder." + second.name] != nil })
            @MainActor func point(_ folder: NetworkShareEntry) throws -> CGPoint {
                let row = try #require(stage.frames["drive.folder." + folder.name])
                return CGPoint(x: row.minX + 60, y: row.midY)
        }
        let away = CGPoint(x: Self.column.width - 40, y: Self.column.height - 40)
        try await stage.hover(at: point(first))
        try await stage.hover(at: away)
        try await Task.sleep(for: .milliseconds(600))
        await stage.settle()
        #expect(model.subject == .empty, "\(layout): the pointer only passed over it")
        try await stage.hover(at: point(second))
        #expect(await stage.until { model.subject.id == "drive|" + second.url.absoluteString }, "\(layout): \(model.subject.id)")
        try await stage.hover(at: away)
        }
    }

    // MARK: The words of the sources

    @Test func theArrowsGoOnFromSourceToSource() async throws {
        let other = URL(fileURLWithPath: "/fixture/second")
        let rig = try Rig(volumes: [Self.root, other])
        defer { rig.close() }
        rig.state.seedForSnapshot(selection: nil, volumes: [Self.root, other])
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        // The words are the first stop of the page.
        stage.window.recalculateKeyViewLoop()
        for _ in 0..<12 where rig.state.isRoot {
            stage.window.selectNextKeyView(nil)
            await stage.settle()
            try await stage.press("\u{F703}", code: 124)
        }
        #expect(await stage.until { rig.state.selection == .volume(Self.root) }, "\(String(describing: rig.state.selection))")
        // The page of the first source comes in; the words over it must still have the keyboard.
        try await Task.sleep(for: .milliseconds(400))
        await stage.settle()
        try await stage.press("\u{F703}", code: 124)
        #expect(await stage.until { rig.state.selection == .volume(other) }, "\(String(describing: rig.state.selection))")
    }

    /// From the list of sources into one with Return, and back with Backspace: the keyboard always has a place, and the arrows go on from it.
    @Test func theKeyboardGoesIntoASourceAndBackWithThePage() async throws {
        // Real folders: what a source holds is listed after its page has come in.
        let base = try ArtworkTestSupport.scratchFolder("drive-room-sources")
        defer { try? FileManager.default.removeItem(at: base) }
        for hasFolders in [true, false] {
            let name = hasFolders ? "full" : "bare"
            let root = base.appendingPathComponent(name + "-one", isDirectory: true), other = base.appendingPathComponent(name + "-two", isDirectory: true)
            // Two sources stand in a row: the other one is under the first.
            let beside = base.appendingPathComponent(name + "-beside", isDirectory: true)
            try #require(RoomLayout.frame(windowSize: Self.size).sourceWall().columns == 2)
            for folder in [root, beside, other] + (hasFolders ? ["a", "b"].map { other.appendingPathComponent($0) } : []) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let rig = try Rig(volumes: [root, beside, other])
            defer { rig.close() }
            rig.session.ui.keyboardFocus.setKeyboardNavigating(true)
            rig.state.seedForSnapshot(selection: nil, volumes: [root, beside, other])
            let stage = await RoomPageStage(rig.page(), size: Self.column)
            defer { stage.close() }
            // To the second row: Tab goes to the wall from the words.
            stage.window.recalculateKeyViewLoop()
            for _ in 0..<12 where rig.state.isRoot {
                stage.window.selectNextKeyView(nil)
                await stage.settle()
                try await stage.press("\u{F701}", code: 125)
                try await stage.press("\r", code: 36)
            }
            #expect(await stage.until { rig.state.selection == .volume(other) }, "\(String(describing: rig.state.selection))")
            #expect(await stage.until { !rig.state.loading && rig.state.files.count == (hasFolders ? 2 : 0) })
            let files = rig.state.files.sorted { $0.name < $1.name }
            if let first = files.first {
                #expect(await stage.until { rig.state.focusedID == first.id }, "the first folder has the keyboard: \(String(describing: rig.state.focusedID))")
                // The two stand side by side in the grid.
                try await stage.press("\u{F703}", code: 124)
                #expect(await stage.until { rig.state.focusedID == files[1].id }, "and the arrows go on from it")
                try await stage.press("\u{7F}", code: 51)
            } else {
                // Nothing in it to stand on: the words have the keyboard, and Left goes back to the source before it.
                try await Task.sleep(for: .milliseconds(500))
                await stage.settle()
                try await stage.press("\u{F702}", code: 123)
                #expect(await stage.until { rig.state.selection == .volume(beside) }, "\(String(describing: rig.state.selection))")
                continue
            }
            #expect(await stage.until { rig.state.isRoot })
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle()
            // The tile of the source that was left: Up goes to the first, and Return opens that one.
            try await stage.press("\u{F700}", code: 126)
            try await stage.press("\r", code: 36)
            #expect(await stage.until { rig.state.selection == .volume(root) }, "\(String(describing: rig.state.selection))")
        }
    }

    /// Tab to the line of a source and Return: the way in with the keyboard.
    private func enter(_ rig: Rig, _ stage: RoomPageStage) async throws {
        stage.window.recalculateKeyViewLoop()
        for _ in 0..<12 where rig.state.isRoot {
            try await stage.tab()
            try await stage.press("\r", code: 36)
        }
        try #require(!rig.state.isRoot, "no line opened")
    }

    enum Elsewhere: CaseIterable { case typing, typingWhatIsNotThere, anotherControl, theWords, aClick, anOverlay }

    /// A listing can take many seconds. Who went on in the meantime keeps the keyboard, for this listing and for the next one.
    @Test(arguments: Elsewhere.allCases) func aListingThatComesLateLeavesTheKeyboardWhereThePersonIs(_ place: Elsewhere) async throws {
        let drive = GatedDrive(), rig = try Rig(volumes: [], drives: [drive])
        defer { rig.close() }
        let found = ["晴空物语", "雾港的回声"].map { NetworkShareEntry(url: drive.rootFolder.url.appendingPathComponent($0), name: $0, kind: .folder, size: nil, modified: nil) } // l10n-ignore
        let keys = rig.monitor(), focus = rig.session.ui.keyboardFocus
        let stage = await RoomPageStage(rig.page(), size: Self.column, monitor: keys)
        defer { stage.close() }
        #expect(await stage.until { rig.state.driveRows.count == 1 })
        try await enter(rig, stage)
        #expect(await stage.until { drive.waiting == 1 && rig.state.loading })
        // The line that was pressed is gone, and SwiftUI has given the keyboard to the words over the page.
        try await Task.sleep(for: .milliseconds(400))
        await stage.settle()
        let words = focus.owners
        try #require(words.count == 1)

        func editor() -> NSTextView? { stage.window.firstResponder as? NSTextView }
        switch place {
        case .typing, .typingWhatIsNotThere:
            try await stage.press("f", code: 3, modifiers: [.command, .option])
            #expect(await stage.until { editor() != nil }, "the filter has the keyboard")
            if place == .typingWhatIsNotThere {
                editor()?.insertText("zz", replacementRange: NSRange(location: NSNotFound, length: 0))
                #expect(await stage.until { rig.state.filter == "zz" })
            }
        case .anotherControl:
            try await stage.tab()
            #expect(await stage.until { focus.owners != words })
        case .theWords:
            // Away from them and back, from the head of the window: now it is the person who wants them.
            stage.window.makeFirstResponder(nil)
            #expect(await stage.until { !focus.isActive })
            for _ in 0..<12 where focus.owners != words { try await stage.tab() }
            try #require(focus.owners == words)
        case .aClick:
            try await stage.click(at: CGPoint(x: 600, y: 700))
            #expect(!focus.isKeyboardNavigating)
        case .anOverlay:
            rig.session.ui.overlay = .palette
        }
        try await Task.sleep(for: .milliseconds(100))
        await stage.settle()
        let owners = focus.owners
        for _ in 0..<2 {
            drive.answer(.success(found))
            #expect(await stage.until { !rig.state.loading && rig.state.files.count == 2 })
            // Longer than the page goes on asking.
            try await Task.sleep(for: .milliseconds(900))
            await stage.settle()
            // The window itself takes the keyboard off a control when an overlay closes.
            #expect(!rig.state.hasKeyboardItemFocus && (focus.owners == owners || place == .anOverlay && !focus.isActive), "\(place): \(focus.owners.count) controls have the keyboard")
            switch place {
            case .typing, .typingWhatIsNotThere: #expect(editor() != nil, "\(place)")
            case .anotherControl, .theWords, .aClick: break
            case .anOverlay: rig.session.ui.overlay = .none
            }
            focus.setKeyboardNavigating(true)
            rig.state.retry()
            #expect(await stage.until { drive.waiting == 1 })
        }
        drive.answer(.success(found))
        #expect(stage.takenByWindow.isEmpty, "\(stage.takenByWindow)")
        await rig.session.controller.shutdown()
    }

    /// Who waited has the first line, however late the listing comes.
    @Test func aListingThatComesLateGivesTheKeyboardToWhoeverWaited() async throws {
        let drive = GatedDrive(), rig = try Rig(volumes: [], drives: [drive])
        defer { rig.close() }
        let found = ["晴空物语", "雾港的回声"].map { NetworkShareEntry(url: drive.rootFolder.url.appendingPathComponent($0), name: $0, kind: .folder, size: nil, modified: nil) } // l10n-ignore
        let stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        #expect(await stage.until { rig.state.driveRows.count == 1 })
        try await enter(rig, stage)
        #expect(await stage.until { drive.waiting == 1 })
        try await Task.sleep(for: .milliseconds(900))
        drive.answer(.success(found))
        #expect(await stage.until { rig.state.focusedID == found[0].id && rig.state.hasKeyboardItemFocus })
        // The two stand side by side in the grid.
        try await stage.press("\u{F703}", code: 124)
        #expect(await stage.until { rig.state.focusedID == found[1].id })
        #expect(stage.takenByWindow.isEmpty, "\(stage.takenByWindow)")
        await rig.session.controller.shutdown()
    }

    enum Nothing: CaseIterable { case anEmptyFolder, aMediaServer, aFailure }

    /// The words over a source that holds nothing to stand on have the keyboard, and the key above Return leads out of it all the same.
    @Test(arguments: Nothing.allCases) func theKeyAboveReturnLeadsOutOfASourceWithNothingInIt(_ kind: Nothing) async throws {
        let drive = GatedDrive(), rig = try Rig(volumes: [], drives: kind == .aMediaServer ? [] : [drive])
        defer { rig.close() }
        if kind == .aMediaServer {
            rig.preferences.value.mediaServers = [MediaServerAccount(kind: .jellyfin, name: "Fixture", baseURL: try #require(URL(string: "http://127.0.0.1:1")), userName: "fixture")]
        }
        let focus = rig.session.ui.keyboardFocus, stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        #expect(await stage.until { stage.frames.keys.contains { $0.hasPrefix("drive.source.") } })
        try await enter(rig, stage)
        if kind != .aMediaServer {
            #expect(await stage.until { drive.waiting == 1 })
            drive.answer(kind == .anEmptyFolder ? .success([]) : .failure(URLError(.badServerResponse)))
        }
        #expect(await stage.until { !rig.state.loading })
        try await Task.sleep(for: .milliseconds(900))
        await stage.settle()
        #expect(focus.holdsKeys && !rig.state.isRoot, "the words have the keyboard")
        try await stage.press("\u{7F}", code: 51)
        #expect(await stage.until { rig.state.isRoot }, "\(kind)")
        #expect(stage.takenByWindow.isEmpty && focus.holdsKeys, "it was the words that heard it, and they keep the keyboard: \(stage.takenByWindow)")
        try await stage.press("\u{7F}", code: 51)
        #expect(rig.state.isRoot, "there is nothing above the list")
        await rig.session.controller.shutdown()
    }

    /// Back in the list the line that was left gets the keyboard once. Who moves on at once is not fetched back.
    @Test func theLineOfTheSourceThatWasLeftTakesTheKeyboardOnlyOnce() async throws {
        let drive = GatedDrive(), rig = try Rig(volumes: [], drives: [drive])
        defer { rig.close() }
        let found = NetworkShareEntry(url: drive.rootFolder.url.appendingPathComponent("晴空物语"), name: "晴空物语", kind: .folder, size: nil, modified: nil) // l10n-ignore
        let focus = rig.session.ui.keyboardFocus, stage = await RoomPageStage(rig.page(), size: Self.column, monitor: rig.monitor())
        defer { stage.close() }
        #expect(await stage.until { rig.state.driveRows.count == 1 })
        try await enter(rig, stage)
        for moves in [false, true] {
            #expect(await stage.until { drive.waiting == 1 })
            drive.answer(.success([found]))
            #expect(await stage.until { rig.state.hasKeyboardItemFocus })
            try await Task.sleep(for: .milliseconds(700))
            await stage.settle()
            let folder = focus.owners
            try await stage.press("\u{7F}", code: 51)
            #expect(rig.state.isRoot)
            // Long enough for the line, and well within the time the page goes on asking.
            try await Task.sleep(for: .milliseconds(150))
            await stage.settle()
            let line = focus.owners
            #expect(line.count == 1 && line.isDisjoint(with: folder), "the line has the keyboard")
            if moves {
                try await stage.tab(back: true)
                // Where the loop of an offscreen window leads nowhere the line lets go all the same.
                if focus.owners == line { stage.window.makeFirstResponder(nil) }
                try await Task.sleep(for: .milliseconds(100))
                await stage.settle()
                let control = focus.owners
                #expect(control != line, "Shift-Tab leaves the line")
                try await Task.sleep(for: .milliseconds(900))
                await stage.settle()
                #expect(focus.owners == control, "and nothing fetches the keyboard back")
            } else {
                try await Task.sleep(for: .milliseconds(900))
                await stage.settle()
                #expect(focus.owners == line, "who stays keeps the line")
                try await stage.press("\r", code: 36)
                #expect(!rig.state.isRoot, "and it is the line of the source that was left")
            }
        }
        await rig.session.controller.shutdown()
    }

    /// The band of light shows whose picture is on the ground; only the rows of a choice are called selected.
    @Test func theBandOfAFolderIsNotSpokenAsASelection() {
        #expect(RoomBeamContext(selection: "a").speaksSelected("a") && !RoomBeamContext(selection: "a").speaksSelected("b"))
        #expect(!RoomBeamContext(selection: "a", speaksSelection: false).speaksSelected("a"))
        var spoken: [String: Bool] = [:]
        struct Row: View {
            let id: String
            let report: (Bool) -> Void
            @Environment(\.roomBeam) private var list
            var body: some View { Color.clear.frame(height: 10).onAppear { report(list?.speaksSelected(AnyHashable(id)) == true) } }
        }
        let lists = VStack {
            RoomBeamList(selection: "a") { Row(id: "a") { spoken["choice"] = $0 } }
            RoomBeamList(selection: "a", speaksSelection: false) { Row(id: "a") { spoken["ground"] = $0 } }
        }
        let host = NSHostingView(rootView: lists.frame(width: 200, height: 40))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 200, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        #expect(spoken == ["choice": true, "ground": false], "\(spoken)")
    }

    @Test func theWayBackStaysWhileANarrowWindowFiltersTheFirstLevelOfASource() async throws {
        let rig = try Rig()
        defer { rig.close() }
        seed(rig, [entry("星环战记", .folder)]) // l10n-ignore
        let size = CGSize(width: 520, height: 700)
        let stage = await RoomPageStage(rig.page(size: size), size: size)
        defer { stage.close() }
        #expect(stage.frames["drive.header.back"] == nil, "the words of the sources are the way out")
        rig.state.isFilterFieldOpen = true
        #expect(await stage.until { stage.frames["drive.header.back"] != nil })
        let back = try #require(stage.frames["drive.header.back"])
        #expect(back.minX >= 0 && back.maxX <= size.width)
        try await stage.click("drive.header.back")
        #expect(await stage.until { rig.state.isRoot })
    }

    @Test func aLongNameOfASourceKeepsItsStateUnderIt() async throws {
        let long = URL(fileURLWithPath: "/fixture/" + String(repeating: "晴空物语的备份磁盘", count: 10)) // l10n-ignore
        let rig = try Rig(volumes: [Self.root, long])
        defer { rig.close() }
        rig.state.seedForSnapshot(selection: nil, volumes: [Self.root, long])
        let stage = await RoomPageStage(rig.page(), size: Self.column)
        defer { stage.close() }
        let tiles = stage.frames.filter { $0.key.hasPrefix("drive.source.") }.values.sorted { $0.minX < $1.minX }
        let width = tiles.first?.width ?? 0
        func line(_ style: FlayerTextStyle) -> CGFloat { let font = FlayerFit.nsFont(style, scale: 1); return font.ascender - font.descender }
        #expect(tiles.allSatisfy { $0.height >= width * 9 / 16 + line(.roomLine) + line(.roomCaption) }, "a line for the name and one for the state: \(tiles)")
        #expect(tiles.count == 2 && tiles.allSatisfy { abs($0.width - tiles[0].width) <= 0.5 && abs($0.height - tiles[0].height) <= 0.5 && $0.minX >= 32 - 0.5 && $0.maxX <= Self.column.width - 32 + 0.5 },
                "the long name is cut in its own line, and the state under it has its place: \(tiles)")
    }
}

extension RoomPageStage {
    /// Until the picture has stayed the same three times in a row, a tenth of a second apart; false when it never does.
    func standsStill() async throws -> Bool {
        var last = try picture().tiffRepresentation, same = 0
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            await settle(1)
            let now = try picture().tiffRepresentation
            same = now == last ? same + 1 : 0
            if same == 3 { return true }
            last = now
        }
        return false
    }
}
