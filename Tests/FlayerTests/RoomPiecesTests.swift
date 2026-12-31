import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The pieces of the main window: where they stand, that a real click reaches the control under it (never the light, the shade or the
/// picture around it), and that the keyboard can do what the mouse can.
@Suite("Room pieces", .serialized, LeavesNoDialog())
@MainActor struct RoomPiecesTests {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    @MainActor private final class Sink { var set: (String, CGRect) -> Void = { _, _ in } }

    /// A view in a window of its own, off the screen. Frames come from the layout probe, clicks and keys go through `window.sendEvent`.
    @MainActor private final class Stage {
        let window: NSWindow
        let host: NSView
        var frames: [String: CGRect] = [:]
        let focus = FlayerKeyboardFocus()

        init<V: View>(_ view: V, size: CGSize, family: FlayerFamily = .room, scale: CGFloat = 1) async {
            _ = NSApplication.shared
            let sink = Sink()
            let root = view
                .environment(\.flayerLayoutProbe) { sink.set($0, $1) }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerTextScale, scale)
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerFamilyRoot(family)
                .flayerHostedRoot(focus: focus)
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = CGRect(origin: .zero, size: size)
            self.host = host
            window = KeyableWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            sink.set = { [weak self] in self?.frames[$0] = $1 }
            await settle()
        }

        func close() { window.contentView = nil; window.close() }

        func settle(_ passes: Int = 6) async {
            for _ in 0..<passes {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                drain()
            }
            host.layoutSubtreeIfNeeded()
        }

        /// Lets the short fade of Reduce Motion end: what is fading out still lies on top.
        func pause() async { try? await Task.sleep(for: .milliseconds(250)); await settle() }

        private func drain() { _ = RunLoop.main.run(mode: .default, before: .distantPast) }

        func click(_ point: CGPoint) async throws {
            let at = NSPoint(x: point.x, y: host.bounds.height - point.y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                                 pressure: type == .leftMouseDown ? 1 : 0)))
            }
            await settle()
        }

        func click(_ id: String) async throws {
            let frame = try #require(frames[id], "no \(id)")
            try await click(CGPoint(x: frame.midX, y: frame.midY))
        }

        func press(_ code: UInt16, _ characters: String) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                               windowNumber: window.windowNumber, context: nil, characters: characters,
                                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            }
            await settle()
        }
        func down() async throws { try await press(125, "\u{F701}") }
        func up() async throws { try await press(126, "\u{F700}") }
        func left() async throws { try await press(123, "\u{F702}") }
        func right() async throws { try await press(124, "\u{F703}") }
        func enter() async throws { try await press(36, "\r") }

        func escape() async throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            await settle()
        }
    }

    /// 影视 on, so that every entry there can be is listed.
    private func everything(_ run: () async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-room-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        preferences.value.vodEnabled = true
        try await FlayerPreferencesStore.$scopedStore.withValue(preferences) { try await run() }
    }

    // MARK: Sidebar

    private static let rows = ["page.house", "page.clock", "page.popcorn", "action.vod", "action.live", "action.nas", "action.open", "action.url", "settings"]

    @Test func theSidebarStandsWhereTheSampleHasItAndEveryRowTakesItsOwnClick() async throws {
        try await everything {
            var got: [String] = []
            let side = HomeSidebar(page: .cinema, select: { got.append("page." + $0.symbol) }, openAction: { got.append("action." + $0.rawValue) },
                                   openSettings: { got.append("settings") }, cinemaEnabled: true)
            let stage = await Stage(side, size: CGSize(width: 216, height: 760)); defer { stage.close() }
            #expect(FlayerMetrics.homeSidebarWidth == 216)
            for (id, top) in [("page.house", CGFloat(104)), ("page.clock", 140), ("page.popcorn", 176), ("action.vod", 248), ("action.nas", 320), ("action.open", 392), ("settings", 710)] {
                let y = try #require(stage.frames["home.side." + id]).minY
                #expect(abs(y - top) <= 3, "\(id) at \(y), in the sample at \(top)")
            }
            for id in Self.rows {
                let frame = try #require(stage.frames["home.side." + id])
                #expect(frame.height == RoomMetrics.sidebarRow && frame.minX == RoomMetrics.sidebarInset, "\(id): \(frame)")
                // At its left, where the light is brightest, and at its far right, where the text has long ended.
                for x in [frame.minX + 3, frame.maxX - 3] { try await stage.click(CGPoint(x: x, y: frame.midY)) }
            }
            #expect(got == Self.rows.flatMap { [$0, $0] })
        }
    }

    @Test func theArrowsWalkTheSidebarAndReturnOpensTheRow() async throws {
        try await everything {
            var got: [String] = []
            let side = HomeSidebar(page: .cinema, select: { got.append($0.symbol) }, openAction: { got.append($0.rawValue) }, openSettings: { got.append("settings") },
                                   cinemaEnabled: true, focusesFirstRow: true)
            for height: CGFloat in [760, 400] {
                got = []
                let stage = await Stage(side, size: CGSize(width: 216, height: height)); defer { stage.close() }
                #expect(stage.focus.isActive, "the first row has the keyboard, height \(height)")
                try await stage.enter()
                try await stage.down()
                try await stage.enter()
                for _ in 0..<12 { try await stage.down() }
                try await stage.enter()
                try await stage.up()
                try await stage.enter()
                #expect(got == ["house", "clock", "settings", "url"], "height \(height): from the first row to the last, also across the part that scrolls")
            }
        }
    }

    // MARK: Drawer

    private struct DrawerHarness: View {
        @StateObject var page = FlayerLocal(HomePage.home)
        var detail: HomeTopRow.DetailBar?
        let log: (String) -> Void

        var body: some View {
            ZStack(alignment: .top) {
                Button { log("behind") } label: { Color.gray }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                HomeTopRow(compact: true, scrolled: false, page: page.value, selectPage: { page.value = $0; log("page." + $0.symbol) },
                           openSearch: { log("search") }, openPalette: { log("palette") }, openAction: { log("action." + $0.rawValue) },
                           detail: detail, pages: [.home, .recents, .cinema])
            }
            .environment(\.flayerOpenSettings) { log("settings") }
        }
    }

    @Test func theMarkOpensTheDrawerAndEveryEntryInItWorksAndClosesIt() async throws {
        try await everything {
            var got: [String] = []
            let stage = await Stage(DrawerHarness { got.append($0) }, size: CGSize(width: 700, height: 600)); defer { stage.close() }
            #expect(stage.frames["home.side.settings"] == nil, "closed to begin with")
            for id in Self.rows {
                got = []
                stage.frames = stage.frames.filter { !$0.key.hasPrefix("home.side.") }
                try await stage.click("home.top.selector")
                let drawer = try #require(stage.frames["home.top.drawer"])
                #expect(drawer == CGRect(x: 0, y: 0, width: 700, height: 600), "the drawer lies over the whole window: \(drawer)")
                try await stage.click("home.side." + id)
                #expect(got == [id])
                try await stage.click("home.side." + id)
                #expect(got == [id], "a second click while it fades does nothing")
                await stage.pause()
                // Closed again: a click where the row was reaches the page.
                try await stage.click(CGPoint(x: 100, y: 300))
                #expect(got == [id, "behind"], "after \(id)")
            }
        }
    }

    @Test func aClickBesideTheDrawerOrEscapeClosesItAndDoesNothingElse() async throws {
        try await everything {
            var got: [String] = []
            let stage = await Stage(DrawerHarness { got.append($0) }, size: CGSize(width: 700, height: 600)); defer { stage.close() }
            try await stage.click("home.top.selector")
            // Inside the drawer, between the rows: nothing happens and it stays.
            try await stage.click(CGPoint(x: 100, y: 500))
            #expect(got.isEmpty)
            try await stage.click(CGPoint(x: 500, y: 400))
            #expect(got.isEmpty, "the click beside it only closes it")
            await stage.pause()
            try await stage.click(CGPoint(x: 500, y: 400))
            #expect(got == ["behind"])
            got = []
            try await stage.click("home.top.selector")
            try await stage.escape()
            await stage.pause()
            try await stage.click(CGPoint(x: 500, y: 400))
            #expect(got == ["behind"], "Escape closed it")
        }
    }

    @Test func aWideDrawerInTheSmallestWindowStillBeginsAtTheEdge() async throws {
        try await everything {
            try await FlayerL10n.$override.withValue(.es) {
                #expect(HomeSidebar.width() * RoomMetrics.drawerShadeSpread > 640)
                let stage = await Stage(DrawerHarness { _ in }, size: CGSize(width: 640, height: 400)); defer { stage.close() }
                try await stage.click("home.top.selector")
                let settings = try #require(stage.frames["home.side.settings"])
                #expect(settings.minX == RoomMetrics.sidebarInset && settings.maxY <= 400 - 15, "\(settings)")
            }
        }
    }

    @Test func theMarkBringsBackASidebarTheUserHid() async throws {
        var shown = 0
        let row = HomeTopRow(compact: true, scrolled: false, page: .home, selectPage: { _ in }, openSearch: {}, openPalette: {}, openAction: { _ in })
            .environment(\.flayerShowSidebar) { shown += 1 }
        let stage = await Stage(row, size: CGSize(width: 1200, height: 300)); defer { stage.close() }
        try await stage.click("home.top.selector")
        #expect(shown == 1 && stage.frames["home.top.drawer"] == nil)
    }

    // MARK: Top row

    private func topFrames(_ row: HomeTopRow, width: CGFloat) async -> [String: CGRect] {
        // The window's layout is known from the start, as in the app: a row that first guesses its margin may change its form once.
        let window = CGSize(width: row.compact ? width : width + FlayerMetrics.homeSidebarWidth, height: 300)
        let stage = await Stage(row.environment(\.roomFrame, RoomLayout.frame(windowSize: window, sidebarHidden: row.compact)), size: CGSize(width: width, height: 300))
        defer { stage.close() }
        return stage.frames.reduce(into: [:]) { if $1.key.hasPrefix("home.top.") { $0[String($1.key.dropFirst(9))] = $1.value } }
    }

    private func row(_ page: HomePage, compact: Bool, detail: HomeTopRow.DetailBar? = nil) -> HomeTopRow {
        HomeTopRow(compact: compact, scrolled: false, page: page, selectPage: { _ in }, openSearch: {}, openPalette: {}, openAction: { _ in }, detail: detail,
                   pages: [.home, .recents, .cinema])
    }

    /// The window server reads the picture under the glass once for each of these layers, in every picture of the way back to the pages.
    private func backdrops(_ layer: CALayer) -> Int {
        (String(describing: type(of: layer)) == "CABackdropLayer" ? 1 : 0) + (layer.sublayers ?? []).reduce(0) { $0 + backdrops($1) }
    }

    @Test(arguments: [(true, CGFloat(798)), (false, 964)]) func theGlassOfTheRowReadsThePictureUnderItOnce(compact: Bool, width: CGFloat) async throws {
        guard #available(macOS 26.0, *) else { return }
        // Real glass, not the flat tint of an offscreen picture.
        let stage = await Stage(row(.home, compact: compact).environment(\.flayerSnapshot, nil), size: CGSize(width: width, height: 300))
        defer { stage.close() }
        await stage.pause()
        let count = backdrops(try #require(stage.host.layer))
        #expect(count == 1, "\(count)")
    }

    @Test func theWideRowHasTheSearchFieldAtTheTextAndTheCommandsAtTheMargin() async throws {
        let f = await topFrames(row(.home, compact: false), width: 964)
        let field = try #require(f["field"]), commands = try #require(f["commands"])
        #expect(field == CGRect(x: 32, y: 16, width: 560, height: 44), "\(field)")
        #expect(commands == CGRect(x: 964 - 32 - 44, y: 16, width: 44, height: 44), "\(commands)")
        // A narrower column takes from the field, never from the buttons.
        let narrow = await topFrames(row(.home, compact: false), width: 600)
        let narrowField = try #require(narrow["field"]), narrowCommands = try #require(narrow["commands"])
        #expect(narrowCommands.width == 44 && narrowField.maxX <= narrowCommands.minX - 10 + 0.5)
        let wide = await topFrames(row(.vod, compact: false), width: 964)
        #expect(wide["field"] == nil && wide["searchIcon"] == nil && wide["commands"]?.width == 44, "影视 has its own field in the page")
    }

    @Test func theButtonsOfTheRowNeverMeetInAnyWidthOrLanguage() async throws {
        let long = String(repeating: "雾港的回声 ", count: 8) // l10n-ignore: an invented title, too long on purpose
        for language in [FlayerL10n.Language.zhHans, .de, .fr, .ru, .ja] {
            try await FlayerL10n.$override.withValue(language) {
                for width: CGFloat in [520, 640, 800, 964, 1300] {
                    let compact = width <= 800
                    for sticky in [false, true] {
                        let bar = HomeTopRow.DetailBar(backTitle: long, backLabel: long, back: {}, stickyTitle: sticky ? long : nil,
                                                       play: sticky ? .init(title: FL("继续播放"), isEnabled: true, action: {}) : nil)
                        for detail in [nil, bar] where !(sticky && detail == nil) {
                            let f = await topFrames(row(.drives, compact: compact, detail: detail), width: width)
                            let order = ["selector", "back", "stickyTitle", "field", "play", "searchIcon", "commands", "settings"].compactMap { f[$0] }
                            let name = "\(language) \(width) sticky \(sticky) detail \(detail != nil)"
                            #expect(order.count >= (compact ? 4 : 2), "\(name)")
                            for (a, b) in zip(order, order.dropFirst()) { #expect(a.maxX <= b.minX + 0.5, "\(name): \(a) \(b)") }
                            let first = try #require(order.first), last = try #require(order.last)
                            #expect(last.maxX <= width - 24 + 0.5, "\(name)")
                            #expect(first.minX >= (compact ? FlayerMetrics.trafficLightClearance : 32) - 0.5, "\(name)")
                            for id in ["selector", "back", "searchIcon", "commands", "settings", "playIcon"] {
                                if let rect = f[id] { #expect(rect.size == CGSize(width: 44, height: 44), "\(name) \(id)") }
                            }
                            #expect((f["back"] != nil) == (detail != nil) && (f["play"] != nil) == sticky, "\(name)")
                            #expect((f["settings"] != nil) == compact && (f["selector"] != nil) == compact, "\(name)")
                        }
                    }
                }
            }
        }
    }

    // MARK: List and words

    private struct ListHarness: View {
        @StateObject var chosen = FlayerLocal(1)
        let log: (Int) -> Void

        var body: some View {
            RoomBeamList(selection: chosen.value, takesFocus: true) {
                ForEach(0..<4) { index in
                    RoomLine(title: "Line \(index)", columns: ["Studio NAS", "14.8 GB"], isCurrent: chosen.value == index) { pick(index) }
                        .roomBeamRow(index) { pick(index) }
                        .flayerLayoutProbe("line.\(index)")
                }
            }
        }

        private func pick(_ index: Int) { chosen.value = index; log(index) }
    }

    @Test func aLineTakesTheClickThroughTheLightAndTheArrowsAndReturnWork() async throws {
        var got: [Int] = []
        let stage = await Stage(ListHarness { got.append($0) }, size: CGSize(width: 640, height: 300)); defer { stage.close() }
        #expect(stage.frames["line.1"] == CGRect(x: 0, y: 44, width: 640, height: 44))
        for index in [1, 3, 0] {
            let frame = try #require(stage.frames["line.\(index)"])
            try await stage.click(CGPoint(x: frame.minX + 2, y: frame.midY))
            try await stage.click(CGPoint(x: frame.maxX - 4, y: frame.maxY - 1))
        }
        #expect(got == [1, 1, 3, 3, 0, 0])
        let keys = await Stage(ListHarness { got.append($0) }, size: CGSize(width: 640, height: 300)); defer { keys.close() }
        got = []
        try await keys.down()
        try await keys.down()
        try await keys.enter()
        try await keys.up()
        try await keys.press(49, " ")
        #expect(got == [2, 1])
    }

    @Test func aLineIsReadAsOneSentence() {
        #expect(RoomLine(title: "4K", columns: ["Studio NAS", "", "62 GB"]) {}.spokenLabel == "4K, Studio NAS, 62 GB")
        #expect(RoomWord(id: 0, title: "Library", count: "860").spokenTitle == "Library, 860")
        #expect(RoomHero<EmptyView>.spokenProgress(0.34, remaining: FL("剩余 \("2")")) == FL("看到 \(FlayerL10n.percent(0.34))") + ", " + FL("剩余 \("2")"))
        #expect(RoomStillCard(title: "T", caption: "C", progress: 0.4) {}.spokenValue == "C, " + FL("已看 \(FlayerL10n.percent(0.4))"))
    }

    @Test func aLineOfWordsChoosesWithTheArrowsSkippingWhatCannotBeChosen() async throws {
        let chosen = FlayerLocal(0)
        let items = [RoomWord(id: 0, title: "One"), RoomWord(id: 1, title: "Two", isEnabled: false), RoomWord(id: 2, title: "Three")]
        let words = RoomWords(items: items, selection: Binding(get: { chosen.value }, set: { chosen.value = $0 }), style: .small)
        #expect(!words.move(-1) && chosen.value == 0, "the key goes on to the page at the ends")
        #expect(words.move(1) && chosen.value == 2)
        #expect(!words.move(1) && chosen.value == 2)
        #expect(words.move(-1) && chosen.value == 0)
    }

    private struct WordsHarness: View {
        @StateObject var chosen = FlayerLocal(0)
        let count: Int
        let log: (Int) -> Void
        var body: some View {
            FlayerSegmented(selection: Binding(get: { chosen.value }, set: { chosen.value = $0; log($0) }),
                            items: (0..<count).map { FlayerSegmentItem(value: $0, title: "Choice \($0)") })
        }
    }

    @Test func aSegmentedControlIsALineOfWordsInTheRoomAndTakesClicksAndArrows() async throws {
        var got: [Int] = []
        let stage = await Stage(WordsHarness(count: 3) { got.append($0) }, size: CGSize(width: 400, height: 60)); defer { stage.close() }
        let width = FlayerSegmented<Int>.naturalWidth((0..<3).map { FlayerSegmentItem(value: $0, title: "Choice \($0)") }, compact: false, scale: 1, family: .room)
        #expect(width > 100 && width < 320)
        try await stage.click(CGPoint(x: width - 14, y: 12))
        #expect(got == [2])
        try await stage.left()
        #expect(got == [2, 1], "after a click the arrows go on from there")
    }

    @Test func aLineOfWordsThatIsTooLongScrollsInsteadOfShrinking() async {
        let items = (0..<12).map { RoomWord(id: $0, title: "A long name \($0)") }
        let stage = await Stage(RoomWords(items: items, selection: .constant(0)), size: CGSize(width: 300, height: 60)); defer { stage.close() }
        func scroll(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroll).first }
        #expect((scroll(stage.host)?.documentView?.frame.width ?? 0) > 1000)
    }

    // MARK: Page, hero, shelf

    private struct Item: Identifiable { let id: Int }

    private struct FirstScreen: View {
        let log: (String) -> Void
        var body: some View {
            ZStack(alignment: .top) {
                RoomPage(page: 0, scrolls: true) { frame in
                    VStack(alignment: .leading, spacing: 0) {
                        RoomHero(title: "Harbor Lights", meta: "2019", progress: 0.4, remaining: "12 min left") {
                            FlayerPillButton(title: "Resume", symbol: "play.fill", style: .prominent, size: .hero) { log("resume") }.flayerLayoutProbe("resume")
                            FlayerPillButton(title: "Start over", size: .hero) { log("restart") }.flayerLayoutProbe("restart")
                            FlayerIconButton(symbol: "info", label: "Details", size: RoomMetrics.heroButton) { log("info") }.flayerLayoutProbe("info")
                        }
                        .frame(height: frame.heroBottom - RoomMetrics.pageTop, alignment: .bottomLeading)
                        RoomShelf(title: "Continue", more: { log("more") }, items: (0..<9).map(Item.init), itemWidth: frame.stillWidth, open: { log("open.\($0.id)") }) { item in
                            RoomStillCard(title: "Film \(item.id)", caption: "12 min left", progress: 0.4, isCurrent: item.id == 0) { log("still.\(item.id)") }
                                .flayerLayoutProbe("still.\(item.id)")
                        }
                        .padding(.top, RoomMetrics.heroShelfGap)
                        Color.clear.frame(height: 900)
                    }
                }
                HomeTopRow(compact: false, scrolled: false, page: .home, selectPage: { _ in }, openSearch: { log("search") }, openPalette: { log("palette") }, openAction: { _ in })
            }
        }
    }

    private func firstScreen(_ log: @escaping (String) -> Void) async -> Stage {
        let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760))
        return await Stage(FirstScreen(log: log).environment(\.roomFrame, frame), size: CGSize(width: frame.contentWidth, height: 760))
    }

    @Test func theHeroAndTheShelfStandWhereTheSampleHasThem() async throws {
        let stage = await firstScreen { _ in }; defer { stage.close() }
        let resume = try #require(stage.frames["resume"]), restart = try #require(stage.frames["restart"]), info = try #require(stage.frames["info"])
        #expect(abs(resume.maxY - 442) <= 1 && resume.minX == 32 && resume.height == 42 && restart.height == 42 && info.size == CGSize(width: 42, height: 42), "\(resume)")
        #expect(abs(restart.minX - resume.maxX - 10) <= 0.5 && abs(info.minX - restart.maxX - 10) <= 0.5)
        let first = try #require(stage.frames["still.0"]), second = try #require(stage.frames["still.1"])
        #expect(abs(first.minX - 32) <= 0.5 && first.width == 236 && abs(second.minX - first.maxX - 18) <= 0.5, "\(first) \(second)")
        // 14 below the shelf's title, whose top is 262 above the window's lower edge.
        #expect(first.minY > 498 + 14 + 18 && first.minY < 498 + 14 + 32, "\(first)")
    }

    @Test func everythingOnTheFirstScreenTakesItsOwnClick() async throws {
        var got: [String] = []
        let stage = await firstScreen { got.append($0) }; defer { stage.close() }
        for id in ["resume", "restart", "info", "still.0", "still.1", "still.2"] { try await stage.click(id) }
        #expect(got == ["resume", "restart", "info", "still.0", "still.1", "still.2"])
        // The lowest and the highest line of a button and of a picture: the shadow room of the shelf and the lifted neighbour do not take them.
        got = []
        let info = try #require(stage.frames["info"]), second = try #require(stage.frames["still.1"])
        try await stage.click(CGPoint(x: info.midX, y: info.maxY - 2))
        try await stage.click(CGPoint(x: second.minX + 8, y: second.minY + 1))
        try await stage.click(CGPoint(x: 80, y: 508))
        try await stage.click(CGPoint(x: 200, y: 38))
        #expect(got == ["info", "still.1", "more", "search"])
    }

    @Test func aShelfTurnsAPageWithItsButtonsAndMovesWithTheArrows() async throws {
        var got: [String] = []
        let stage = await firstScreen { got.append($0) }; defer { stage.close() }
        func shelf(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, (scroll.documentView?.frame.width ?? 0) > scroll.contentSize.width + 200 { return scroll }
            return view.subviews.lazy.compactMap(shelf).first
        }
        let scroll = try #require(shelf(stage.host))
        #expect(abs(scroll.convert(scroll.bounds, to: stage.host).maxX - stage.host.bounds.maxX) <= 1, "the row runs to the window's edge")
        // A click gives a picture the keyboard; the arrows go on from it and Return opens.
        try await stage.click("still.1")
        try await stage.right()
        try await stage.enter()
        try await stage.left()
        try await stage.left()
        try await stage.enter()
        #expect(got == ["still.1", "open.2", "open.0"], "\(got)")
        let before = scroll.contentView.bounds.minX
        for _ in 0..<8 { try await stage.right() }
        #expect(scroll.contentView.bounds.minX > before + 400, "the row follows the keyboard")
        try await stage.enter()
        #expect(got.last == "open.8")
    }

    @Test func whatHasScrolledUnderTheTopRowTakesNoClick() async throws {
        var got: [String] = []
        let page = RoomPage(page: 0) { _ in
            VStack(spacing: 0) { ForEach(0..<40) { index in Button { got.append("\(index)") } label: { Color.gray.frame(height: 40) }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled() } }
        }
        let stage = await Stage(page, size: CGSize(width: 700, height: 500)); defer { stage.close() }
        func scroller(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroller).first }
        let scroll = try #require(scroller(stage.host))
        try await stage.click(CGPoint(x: 300, y: 100))
        #expect(got == ["0"], "the first line is at 96")
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 400)); scroll.reflectScrolledClipView(scroll.contentView)
        await stage.settle()
        try await stage.click(CGPoint(x: 300, y: 30))
        #expect(got == ["0"], "faded out up there")
        try await stage.click(CGPoint(x: 300, y: 120))
        #expect(got.count == 2)
    }

    @Test func thePageGoesWhileSomethingLiesOverItAndComesBack() async throws {
        let cover = RoomCover(), open = FlayerLocal(false)
        struct Harness: View {
            @ObservedObject var open: FlayerLocal<Bool>
            let hit: () -> Void
            var body: some View {
                ZStack {
                    RoomPage(page: 0, scrolls: false) { _ in Button(action: hit) { Color.gray.frame(height: 300) }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled() }
                    if open.value { RoomDrawer(width: 216, close: {}) { Color.clear } }
                }
            }
        }
        var hits = 0
        let stage = await Stage(Harness(open: open) { hits += 1 }.environment(\.roomCover, cover), size: CGSize(width: 700, height: 400)); defer { stage.close() }
        #expect(!cover.isCovered)
        open.value = true
        await stage.settle()
        #expect(cover.isCovered)
        open.value = false
        await stage.pause()
        #expect(!cover.isCovered)
        try await stage.click(CGPoint(x: 300, y: 100))
        #expect(hits == 1)
    }

    // MARK: Dialog, toast, list screen

    @Test func theDialogOfTheRoomKeepsItsKeysAndItsColumn() async throws {
        var got: [String] = []
        for destructive in [false, true] {
            got = []
            let dialog = FlayerDialogFrame(title: "Match", message: "Text", confirmTitle: "OK", isDestructive: destructive, onCancel: { got.append("cancel") }, onConfirm: { got.append("ok") }) {
                Text("form").frame(maxWidth: .infinity).flayerLayoutProbe("form")
            }
            let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760))
            let stage = await Stage(RoomDialogStage { dialog }.environment(\.roomFrame, frame), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            let form = try #require(stage.frames["form"])
            #expect(abs(form.width - 520) <= 1 && abs(form.midX - (216 + 964 / 2)) <= 1, "in the middle of the content column: \(form)")
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: stage.window.windowNumber, context: nil,
                                                      characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            #expect(stage.window.performKeyEquivalent(with: event))
            await stage.settle()
            try await stage.escape()
            #expect(got == [destructive ? "cancel" : "ok", "cancel"], "destructive \(destructive)")
        }
    }

    @Test func aListScreenClosesWithEscapeAndBesideItsColumnButNotInIt() async throws {
        var closed = 0, got = 0
        let screen = RoomListScreen(close: { closed += 1 }) { _ in
            Button { got += 1 } label: { Color.gray.frame(height: 40) }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled().flayerLayoutProbe("row")
        }
        let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760))
        let stage = await Stage(screen.environment(\.roomFrame, frame), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
        let row = try #require(stage.frames["row"])
        #expect(row.minX == 248 && row.width == 640)
        try await stage.click("row")
        #expect(got == 1 && closed == 0)
        try await stage.click(CGPoint(x: 1100, y: 600))
        #expect(closed == 1)
        try await stage.escape()
        #expect(closed == 2)
    }

    @Test func theEmptySpaceUnderAListClosesItToo() async throws {
        var closed = 0, got = 0
        let row = Button { got += 1 } label: { Color.gray.frame(height: 40) }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled().flayerLayoutProbe("row")
        let finder = RoomListScreen(close: { closed += 1 }) { _ in RoomFinderList(selection: 0) { row } }
        let titled = RoomTitledScreen(title: "Title", close: { closed += 1 }) {
            GeometryReader { proxy in FlayerScrollView { row.roomClosesBelow(proxy.size.height, margin: FlayerSpace.xxl) } }
        }
        let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760))
        for screen in [AnyView(finder), AnyView(titled)] {
            closed = 0; got = 0
            let stage = await Stage(screen.environment(\.roomFrame, frame), size: CGSize(width: 1180, height: 760))
            try await stage.click("row")
            #expect(got == 1 && closed == 0)
            try await stage.click(CGPoint(x: 500, y: 600))
            #expect(got == 1 && closed == 1)
            // The space every list leaves at its end is empty too.
            let last = try #require(stage.frames["row"])
            try await stage.click(CGPoint(x: last.midX, y: last.maxY + 20))
            #expect(got == 1 && closed == 2)
            stage.close()
        }
    }

    /// The space under the last row is as high as it was, and a long list can be scrolled that far.
    @Test func aListLeavesTheSameSpaceAtItsEnd() async throws {
        let rows = Color.gray.frame(height: 900)
        for margin in [RoomMetrics.finderFadeBottom, FlayerSpace.xxl] {
            #expect(fitting(rows.roomClosesBelow(300, margin: margin), width: 200).height == 900 + margin)
            #expect(fitting(Color.gray.frame(height: 40).roomClosesBelow(300, margin: margin), width: 200).height == 300)
        }
    }

    @Test func favouritesAndScenesCloseFromRightBelowTheLastRow() async throws {
        try await withSession { session in
            let library = session.controller.library
            _ = library.toggleFavorite(url: URL(fileURLWithPath: "/Fixture/fixture.mkv"))
            library.refreshFavorites()
            try #require(library.favoriteItems.count == 1)
            session.model.duration = 2_400
            let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 1400))
            let screens: [(String, FlayerOverlay, AnyView)] = [("favorites.rows", .favorites, AnyView(FavoritesView(session: session, library: library))),
                                                               ("scenes.rows", .sceneBrowser(.time), AnyView(SceneBrowserView(session: session, source: .time)))]
            for (rows, overlay, screen) in screens {
                session.ui.overlay = overlay
                let stage = await Stage(screen.environment(\.roomFrame, frame), size: CGSize(width: 1180, height: 1400)); defer { stage.close() }
                await stage.pause()
                let last = try #require(stage.frames[rows], "\(rows)")
                try #require(last.height > 20 && last.maxY < 1300, "\(rows): \(last)")
                try await stage.click(CGPoint(x: last.midX, y: last.maxY + 20))
                #expect(session.ui.overlay == .none, "\(rows)")
            }
        }
    }

    // MARK: Quick search

    private func withSession(_ body: (FlayerSession) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("room-search")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library))
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        store.attach(to: session)
        try await FlayerPreferencesStore.$scopedStore.withValue(store) { try await body(session) }
    }

    @Test func aClickOnACategoryLeavesTheKeyboardWithTheField() async throws {
        try await withSession { session in
            // The rows are commands: which one runs is noted, and nothing it would open is opened.
            let runtime = try #require(session.controller.commandRuntime)
            var ran: [FlayerCommandID] = []
            runtime.didAcceptCommand = { ran.append($0) }
            runtime.inputHandler = nil
            runtime.interactionHandler = { _ in true }
            session.ui.overlay = .quickSearch(.files)
            let stage = await Stage(QuickSearchView(session: session, initialScope: .files), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            func text() -> String? { (stage.window.firstResponder as? NSTextView)?.string }
            try await stage.press(0, "a")
            #expect(text() == "a")
            try await stage.click("roomWords." + FlayerQuickSearchScope.menus.title)
            #expect(text() == "a", "the field has the keyboard")
            // Between two words as well, and nothing is chosen or closed there.
            let words = FlayerQuickSearchScope.allCases.compactMap { stage.frames["roomWords." + $0.title] }.sorted { $0.minX < $1.minX }
            try #require(words.count > 1 && words[1].minX - words[0].maxX > 4)
            try await stage.click(CGPoint(x: (words[0].maxX + words[1].minX) / 2, y: words[0].midY))
            #expect(text() == "a", "a click between two categories leaves the keyboard with the field")
            #expect(session.ui.overlay == .quickSearch(.files))
            try await stage.press(32, "u")
            #expect(text() == "au", "what was typed stays")
            for _ in 0..<2 { try await stage.press(51, "\u{7f}") }
            let before = stage.frames["quickSearch.preview.title"]
            #expect(before != nil)
            try await stage.down()
            #expect(text() == "", "the arrows move the row, not the category")
            let rows = CommandPaletteIndex.search("", in: CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey), recent: [])
            try await stage.enter()
            #expect(session.ui.overlay != .quickSearch(.files), "Return runs the row")
            #expect(ran == [rows[1].id], "the second row, and only that")
            #expect(FlayerDialog.frontDialogWindow == nil)
        }
    }

    @Test func aWordThatIsNotBesideAFieldKeepsItsKeyboardAndItsArrows() async throws {
        struct Harness: View {
            @StateObject var chosen = FlayerLocal(0)
            let log: (Int) -> Void
            var body: some View {
                RoomWords(items: (0..<3).map { RoomWord(id: $0, title: "W\($0)") }, selection: Binding(get: { chosen.value }, set: { chosen.value = $0; log($0) }), style: .small)
            }
        }
        var got: [Int] = []
        let stage = await Stage(Harness { got.append($0) }, size: CGSize(width: 400, height: 60)); defer { stage.close() }
        try await stage.click("roomWords.W1")
        try await stage.right()
        try await stage.left()
        #expect(got == [1, 2, 1])
    }

    /// Every category is in sight, or the line scrolls to it; none is cut off for good, and the results keep their width.
    @Test func theCategoriesOfQuickSearchFitOrScroll() async throws {
        try await withSession { session in
            for language in FlayerL10n.Language.allCases {
                for size in FlayerTextSize.allCases {
                    for width in [CGFloat(640), 700, 1180] {
                        try await FlayerL10n.$override.withValue(language) {
                            let frame = RoomLayout.frame(windowSize: CGSize(width: width, height: 760))
                            let column = min(frame.innerWidth, RoomMetrics.textColumn)
                            for scope in [FlayerQuickSearchScope.allCases.first!, FlayerQuickSearchScope.allCases.last!] {
                                let stage = await Stage(QuickSearchView(session: session, initialScope: scope).environment(\.roomFrame, frame),
                                                        size: CGSize(width: width, height: 760), scale: size.scale)
                                defer { stage.close() }
                                let word = try #require(stage.frames["roomWords." + scope.title]), line = try #require(stage.frames["quickSearch.scopes"])
                                #expect(word.minX >= frame.lead - 1 && word.maxX <= frame.lead + column + 1, "\(language) \(size) \(width) \(scope): \(word)")
                                #expect(line.width <= column + 1, "\(language) \(size) \(width): the line makes the column wider, \(line)")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Escape while something is being composed

    @Test func escapeTakesBackACompositionBeforeItClosesASearch() async throws {
        try await withSession { session in
            let screens: [(FlayerOverlay, AnyView)] = [(.quickSearch(.files), AnyView(QuickSearchView(session: session, initialScope: .files))),
                                                       (.palette, AnyView(CommandPaletteView(session: session))),
                                                       (.mediaSearch, AnyView(MediaSearchView(session: session)))]
            for (overlay, screen) in screens {
                session.ui.overlay = overlay
                let stage = await Stage(screen, size: CGSize(width: 1180, height: 760)); defer { stage.close() }
                let editor = try #require(stage.window.firstResponder as? NSTextView, "\(overlay)")
                editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                try #require(editor.hasMarkedText())
                try await stage.escape()
                #expect(session.ui.overlay == overlay, "\(overlay) stays")
                #expect(!editor.hasMarkedText() && editor.string.isEmpty, "\(overlay): only the composition is gone, \(editor.string)")
                try await stage.escape()
                #expect(session.ui.overlay == .none, "\(overlay): the next one closes it")
            }
        }
    }

    /// The field and what is bound to it: SwiftUI passes nothing on before the word is done, also when the field reports a change, so a
    /// search never goes on for a word that was taken back.
    @Test func aCompositionThatIsTakenBackIsGoneFromTheSearchToo() async throws {
        final class Bound { var text = "" }
        struct Search: View {
            @StateObject var text = FlayerLocal("")
            @FocusState var focused: Bool
            let log: (String) -> Void
            var body: some View {
                RoomDialogStage(close: {}) {
                    TextField("", text: $text.value).focused($focused).onAppear { focused = true }.onChange(of: text.value) { log($1) }
                }
            }
        }
        let nowhere = NSRange(location: NSNotFound, length: 0)
        // `told`: the field has reported a change in the middle of the word, as it does for an input method.
        for (typed, told) in [("", false), ("ab", false), ("", true), ("ab", true)] {
            let bound = Bound()
            let stage = await Stage(Search { bound.text = $0 }, size: CGSize(width: 640, height: 400)); defer { stage.close() }
            let editor = try #require(stage.window.firstResponder as? NSTextView)
            if !typed.isEmpty { editor.insertText(typed, replacementRange: nowhere); await stage.settle() }
            #expect(bound.text == typed)
            editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: nowhere)
            if told { editor.didChangeText() }
            await stage.settle()
            #expect(editor.hasMarkedText() && bound.text == typed, "\(told): \(bound.text)")
            print("while composing after '\(typed)' (\(told)) the binding holds '\(bound.text)'")
            try await stage.escape()
            #expect(!editor.hasMarkedText() && editor.string == typed && bound.text == typed, "\(editor.string) \(bound.text)")
        }
        // The real search: Return runs the first row of the empty search, not of the word.
        try await withSession { session in
            let runtime = try #require(session.controller.commandRuntime)
            var ran: [FlayerCommandID] = []
            runtime.didAcceptCommand = { ran.append($0) }
            runtime.inputHandler = nil
            runtime.interactionHandler = { _ in true }
            session.ui.overlay = .quickSearch(.menus)
            let stage = await Stage(QuickSearchView(session: session, initialScope: .menus), size: CGSize(width: 1180, height: 760)); defer { stage.close() }
            let editor = try #require(stage.window.firstResponder as? NSTextView)
            editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: nowhere)
            await stage.settle()
            try await stage.escape()
            try await stage.enter()
            let rows = CommandPaletteIndex.search("", in: CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey), recent: [])
            #expect(ran == [rows[0].id])
        }
    }

    @Test func aToastTakesNoClicks() async throws {
        var got = 0
        let view = Button { got += 1 } label: { Color.gray }.buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
            .roomToast(.constant(RoomToastMessage(text: "Added to the list")))
        let stage = await Stage(view, size: CGSize(width: 500, height: 300)); defer { stage.close() }
        try await stage.click(CGPoint(x: 250, y: 300 - RoomMetrics.toastBottom - RoomMetrics.toastHeight / 2))
        #expect(got == 1)
    }

    // MARK: The shared controls in the room

    private func fitting<V: View>(_ view: V, width: CGFloat? = nil, family: FlayerFamily = .room) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width).environment(\.flayerTextScale, 1).flayerFamilyRoot(family))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test func theRoomKeepsTheHeightsAndAddsTheHeroSize() {
        for family in [FlayerFamily.room, .surface, .onVideo] {
            for style in [FlayerPillButton.Style.prominent, .secondary, .ghost, .destructive, .destructiveConfirm] {
                for (size, height) in [(FlayerPillButton.Size.regular, CGFloat(34)), (.compact, 26), (.hero, 42)] {
                    #expect(fitting(FlayerPillButton(title: "Play", symbol: "play.fill", style: style, size: size) {}, family: family).height == height, "\(family) \(style) \(size)")
                }
            }
            #expect(fitting(FlayerRow(title: "Row") {}, width: 300, family: family).height == 34)
        }
        for style in FlayerCapsuleButton.Style.allCases { #expect(fitting(FlayerCapsuleButton(title: "Play", style: style, size: .hero) {}).height == 42) }
        #expect(fitting(FlayerField(placeholder: "Search", text: .constant(""), style: .search), width: 300).height == 44)
        #expect(fitting(FlayerField(placeholder: "Search", text: .constant(""), style: .search), width: 300, family: .surface).height == 30)
        #expect(fitting(FlayerField(placeholder: "Address", text: .constant("")), width: 300).height == 34)
        // A long title makes a hero button wider; it is never cut or squeezed.
        let label = fitting(Text("Wiedergabe von Anfang an fortsetzen").flayerFont(.roomButton)).width
        #expect(abs(fitting(FlayerPillButton(title: "Wiedergabe von Anfang an fortsetzen", size: .hero) {}).width - label - 40) < 1)
    }

    @Test func onlyWhatFloatsIsGlassAndOnlyInTheRoom() {
        typealias Pill = FlayerPillButton
        #expect(Pill.isGlass(family: .room, style: .secondary, isEnabled: true) && Pill.isGlass(family: .room, style: .destructive, isEnabled: true))
        for style in [Pill.Style.prominent, .ghost, .destructiveConfirm] { #expect(!Pill.isGlass(family: .room, style: style, isEnabled: true)) }
        #expect(!Pill.isGlass(family: .room, style: .secondary, isEnabled: true, onGlass: true))
        #expect(FlayerIconButton.isGlass(family: .room, size: 32) && !FlayerIconButton.isGlass(family: .room, size: FlayerMetrics.rowButton))
        for family in [FlayerFamily.surface, .onVideo] {
            #expect(!Pill.isGlass(family: family, style: .secondary, isEnabled: true) && !FlayerIconButton.isGlass(family: family, size: 44))
            #expect(FlayerBadge.ground(family: family, onPicture: true) == .capsule && FlayerBadge.ground(family: family, onPicture: false) == .capsule)
        }
        #expect(FlayerBadge.ground(family: .room, onPicture: false) == .bare && FlayerBadge.ground(family: .room, onPicture: true) == .picture)
        #expect(FlayerMarkStyle.color(family: .room) == .white && FlayerMarkStyle.color(family: .surface) == FlayerPalette.accent)
        #expect(ErrorCard.usesNotice(.room))
    }

    @Test func aPictureGrowsOnlyWithoutReduceMotion() {
        #expect(RoomStillCard.scale(isCurrent: true, isHovering: false, reduceMotion: false) == 1.045)
        #expect(RoomStillCard.scale(isCurrent: false, isHovering: true, reduceMotion: false) == 1.02)
        #expect(RoomStillCard.scale(isCurrent: false, isHovering: true, reduceMotion: true) == 1)
        #expect(RoomStillCard.scale(isCurrent: false, isHovering: false, reduceMotion: false) == 1)
        #expect(FlayerMotion.resolvedKind(.words, reduceMotion: true) == .fade && FlayerMotion.resolvedKind(.slide(-18), reduceMotion: true) == .fade)
    }

    @Test func anEmptyStateStandsWhereAHeroDoes() async throws {
        #expect(FlayerEmptyState.roomBottom(containerHeight: 760) == 318 && FlayerEmptyState.roomBottom(containerHeight: 400) == nil)
        let state = FlayerEmptyState(symbol: "film", title: "Nothing here", message: "Open a file.", actionTitle: "Open", action: {}, scale: .large)
        let stage = await Stage(state, size: CGSize(width: 900, height: 760)); defer { stage.close() }
        let block = try #require(stage.frames["emptyState.block"])
        #expect(block.minX == 0 && abs(block.maxY - 442) <= 1, "\(block)")
        #expect(stage.frames["emptyState.tile"] == nil, "no icon square in the room")
    }
}
