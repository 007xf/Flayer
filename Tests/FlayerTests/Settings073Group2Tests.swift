import AppKit
import SwiftUI
import Testing
@testable import Flayer

extension FlayerRenderExpected {
    static let settings073: [String] = ["overlay-palette-shortcuts", "overlay-media-search-commands",
                                        "match-dialog-error-no-picture", "match-dialog-no-services-no-picture"]
}

/// 0.8.0 ui-settings, group 2: the two address sheets, the command rows, the live browser, the smart playlists.
@Suite("Settings073 group 2: windows, command palette, live browser", .serialized)
@MainActor struct Settings073Group2Tests {
    private final class Frames { var all: [String: CGRect] = [:] }

    private func settle(_ host: NSView) {
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    /// An offscreen host that is never ordered on screen; `frames` holds the layout probes of the mounted view.
    private func hosted<V: View, R>(_ view: V, width: CGFloat, height: CGFloat, dark: Bool = false, standsInForGlass: Bool = false,
                                    inspect: (NSWindow, NSView, Frames) throws -> R) rethrows -> R {
        _ = NSApplication.shared
        let frames = Frames()
        // Pixel reads need an opaque ground: on a clear one, black ink and the ground both read as zero.
        let root = view.frame(width: width, height: height, alignment: .top)
            .background(dark ? Color.black : Color.white)
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { name, frame in frames.all[name] = frame }
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerHoverOverride, false)
            .environment(\.colorScheme, dark ? .dark : .light)
            // Glass cannot be captured offscreen and hides what is drawn over it; the pictures of `--render-ui` use the same stand-in.
            .environment(\.flayerSnapshot, standsInForGlass ? FlayerSnapshotContext() : nil)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        settle(host)
        return try inspect(window, host, frames)
    }

    private func withSession<R>(_ body: (FlayerSession) throws -> R) throws -> R {
        let folder = try ArtworkTestSupport.scratchFolder("settings073-2")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        store.attach(to: session)
        return try FlayerPreferencesStore.$scopedStore.withValue(store) { try body(session) }
    }

    private typealias RGB = (r: CGFloat, g: CGFloat, b: CGFloat)

    private func pixels(_ host: NSView, in area: CGRect) throws -> [RGB] {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let sx = CGFloat(rep.pixelsWide) / rep.size.width, sy = CGFloat(rep.pixelsHigh) / rep.size.height
        var result: [RGB] = []
        for y in max(Int(area.minY * sy), 0)..<min(Int(area.maxY * sy), rep.pixelsHigh) {
            for x in max(Int(area.minX * sx), 0)..<min(Int(area.maxX * sx), rep.pixelsWide) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) { result.append((c.redComponent, c.greenComponent, c.blueComponent)) }
            }
        }
        return result
    }

    /// The difference between the darkest and the lightest pixel of an area: 0 for a plain ground.
    private func spread(_ host: NSView, in area: CGRect) throws -> CGFloat {
        let values = try pixels(host, in: area).map { $0.r + $0.g + $0.b }
        return (values.max() ?? 0) - (values.min() ?? 0)
    }

    // MARK: S5

    @Test func theAddressDialogsHaveNoTileAndNoCrossAndEscapeCancels() throws {
        try withSession { session in
            for (overlay, sheet) in [(FlayerOverlay.openURL, AnyView(OpenURLSheet(session: session))),
                                     (FlayerOverlay.live, AnyView(LiveOpenSheet(session: session)))] {
                session.ui.overlay = overlay
                hosted(sheet, width: 640, height: 600) { window, _, frames in
                    #expect(frames.all["dialog.title"] != nil && frames.all["sheet.symbolTile"] == nil, "\(overlay)")
                    #expect(frames.all["sheet.close"] == nil, "\(overlay): a cross beside 取消")
                    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
                    _ = window.performKeyEquivalent(with: escape)
                    _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
                    #expect(session.ui.overlay == .none, "\(overlay): Escape did not cancel")
                }
            }
        }
    }

    @Test func theOtherSheetsKeepTheirPlainSymbolAndCross() {
        let sheet = FlayerSheet(title: "Title", symbol: "star", onClose: {}) { Text(verbatim: "content") }
        hosted(sheet, width: 560, height: 200) { _, _, frames in
            #expect(frames.all["sheet.symbolTile"] == nil)
            #expect(frames.all["sheet.close"] != nil)
        }
    }

    @Test func theHandoffDialogsButtonsAreBothFortyTwoHighForEveryKind() throws {
        let services = HandoffSheetServices(icon: { _ in .symbol("arrow.down.circle") }, fileSize: { _ in 2_400_000 })
        let target = HandoffTarget(bundleIdentifier: "example.invalid.downloader", displayName: "Downloader",
                                   applicationURL: URL(fileURLWithPath: "/Fixture/Applications/Downloader.app"),
                                   kind: .bitTorrentClient, method: .openDirectly)
        let magnet = HandoffViewsTests.magnet(HandoffViewsTests.hashA, name: "雾港的回声")
        let torrent = HandoffItem.torrentFile(URL(fileURLWithPath: "/Fixture/a.torrent"))
        for (items, preselected) in [([magnet], Optional(target)), ([torrent], Optional(target)), ([magnet], nil), ([torrent], nil)] {
            let sheet = HandoffConfirmSheet(items: items, candidates: preselected.map { [$0] } ?? [], preselected: preselected,
                                            services: services, finish: { _ in })
            let width = FlayerMetrics.handoffSheetWidth
            try hosted(sheet, width: width, height: 620) { _, host, frames in
                let primary = try #require(frames.all["handoff.primary"])
                #expect(primary.height == RoomMetrics.heroButton, "primary \(primary)")
                // The cancel capsule beside it: the column through the middle of its right end.
                let column = CGRect(x: primary.minX - RoomMetrics.heroActionGap - RoomMetrics.heroButton / 2, y: primary.minY - 6, width: 1,
                                    height: primary.height + 12)
                let strip = try pixels(host, in: column)
                let ground = try #require(strip.first)
                let filled = strip.filter { abs($0.r - ground.r) > 0.02 }.count
                let scale = CGFloat(strip.count) / column.height
                #expect(CGFloat(filled) / scale >= RoomMetrics.heroButton - 2, "cancel fill is \(CGFloat(filled) / scale) high")
            }
        }
    }

    // MARK: S7

    private func paletteItems(_ session: FlayerSession) -> [CommandPaletteIndex.Item] {
        CommandPaletteIndex.search("", in: CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey), recent: [])
    }

    private func checkRows(_ view: AnyView, ids: [FlayerCommandID], long: String, height: CGFloat) throws {
        try hosted(view, width: 1000, height: height, dark: true, standsInForGlass: true) { _, host, frames in
            let viewport = try #require(frames.all["palette.viewport"])
            let all = frames.all.filter { $0.key.hasPrefix("palette.row.") }.values
            #expect(!all.isEmpty && all.allSatisfy { $0.height == RoomMetrics.lineHeight }, "every command is one line")
            // The list begins under the field; what runs on below fades out at its lower edge.
            #expect(abs((all.map(\.minY).min() ?? 0) - RoomMetrics.finderFirstRow) <= 1 && viewport.maxY <= height + 0.5, "\(viewport)")
            let columns = ids.prefix(5).compactMap { frames.all["palette.shortcut." + $0.rawValue] }
            #expect(columns.count == 5)
            let wanted = ceil(FlayerFit.textWidth(long, font: FlayerFit.nsFont(.roomCaption, scale: 1)))
            #expect(wanted > FlayerMetrics.paletteShortcutMinWidth)
            for column in columns { #expect(abs(column.width - wanted) <= 0.5 && abs(column.maxX - columns[0].maxX) <= 0.5, "\(column) wanted \(wanted)") }
            // The bound rows have ink in the column, the others none.
            #expect(try spread(host, in: columns[0]) > 0.2)
            #expect(try spread(host, in: columns[1]) < 0.05)
        }
    }

    @Test func theCommandListsShowTheUsersBindingInOneColumn() throws {
        try withSession { session in
            let ids = paletteItems(session).map(\.id)
            let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
            bindings.bind(FlayerKeyChord(key: "j", command: true), to: ids[0])
            // Bound on a row far down: the column is as wide for every row.
            let long = FlayerKeyChord(key: "keypadenter", command: true, option: true, control: true, shift: true)
            let text = "⌃⌥⇧⌘" + "⌤"
            #expect(long.display == text)
            let wider = FlayerKeyChord(key: "space", command: true, option: true, control: true, shift: true)
            bindings.bind(wider, to: ids[30])
            try checkRows(AnyView(CommandPaletteView(session: session, bindings: bindings)), ids: ids, long: wider.display, height: 700)
            try checkRows(AnyView(MediaSearchView(session: session, initialQuery: ">", bindings: bindings)), ids: ids, long: wider.display, height: 700)
            try checkRows(AnyView(CommandPaletteView(session: session, bindings: bindings)), ids: ids, long: wider.display, height: 400)
        }
    }

    @Test func bothKindsOfResultsHaveTheSamePlaceWithManyResults() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("073-media-search-height")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                         playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                         library: library)
        let session = FlayerSession(controller: player)
        session.home.start()
        let suffixes = ["甲", "乙", "丙", "丁", "戊", "己", "庚", "辛", "壬", "癸", "子", "丑", "寅", "卯", "辰", "巳", "午", "未"]
        for (index, suffix) in suffixes.enumerated() {
            let name = "晴空物语\(suffix) (\(2001 + index))"
            let file = folder.appendingPathComponent("\(name).mkv")
            try Data().write(to: file)
            library.noteOpened(source: MediaSource(url: file, title: name))
        }
        await session.home.model.refreshAndWait()
        try #require(session.home.model.model.allTitles.count >= 15)
        let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())

        var media = CGRect.zero, commands = CGRect.zero
        try hosted(MediaSearchView(session: session, initialQuery: "晴空物语", bindings: bindings), width: 1000, height: 560) { _, _, frames in
            media = try #require(frames.all["mediaSearch.mediaList"])
        }
        try hosted(MediaSearchView(session: session, initialQuery: ">", bindings: bindings), width: 1000, height: 560) { _, _, frames in
            commands = try #require(frames.all["palette.viewport"])
        }
        // Typing ">" changes the lines, not where they stand.
        #expect(media == commands && media.height > 400, "media \(media), commands \(commands)")
    }

    @Test func aCommandRowDrawsNoStandInSymbolAndKeepsTheEnglishNameForTheTooltip() throws {
        let catalog = try CommandCatalog()
        try FlayerL10n.$override.withValue(.zhHans) {
            let entry = try #require(catalog.entries.first { $0.symbolName == nil && !$0.path.isEmpty
                && FlayerCommandText.title($0.titleEN) != FlayerCommandText.title($0) })
            let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
            let chord = FlayerKeyChord(key: "y", command: true, option: true)
            bindings.bind(chord, to: entry.id)
            let row = PaletteRow(item: entry, state: FlayerCommandState(), bindings: bindings, action: {})
            #expect(row.shortcut == chord.display)
            let english = FlayerCommandText.title(entry.titleEN)
            #expect(row.detail == FlayerCommandText.path(entry).joined(separator: " › "))
            #expect(row.helpText.hasPrefix(english + "\n"))
            try hosted(row, width: 600, height: RoomMetrics.lineHeight) { _, host, frames in
                let title = try #require(frames.all["palette.title." + entry.id.rawValue])
                #expect(abs(title.minX - RoomMetrics.beamLead) <= 0.5, "the title stands where the text of the page does: \(title)")
                #expect(try spread(host, in: CGRect(x: 0, y: 0, width: title.minX - 1, height: RoomMetrics.lineHeight)) < 0.05, "a symbol is drawn for a command that has none")
            }
        }
    }

    /// The catalogue's 移除所有名单 is two entries with one action; the key belongs to the one the list leaves out.
    @Test func aMergedCommandsBindingIsShownInBothCommandLists() throws {
        try FlayerL10n.$override.withValue(.zhHans) {
            try withSession { session in
                let kept = FlayerCommandID(rawValue: "flayer.menu.101_0_9_9_4_2"), dropped = FlayerCommandID(rawValue: "flayer.menu.111_0_7_2")
                let listed = CommandPaletteIndex.items(for: session.commandEntries, actionKey: session.commandActionKey).map(\.id)
                try #require(listed.contains(kept) && !listed.contains(dropped))
                let bindings = FlayerKeyBindings(defaults: FlayerInMemoryDefaults())
                let chord = FlayerKeyChord(key: "space", command: true, option: true, control: true, shift: true)
                bindings.bind(chord, to: dropped)
                let wanted = ceil(FlayerFit.textWidth(chord.display, font: FlayerFit.nsFont(.roomCaption, scale: 1)))
                let search = MediaSearchView(session: session, initialQuery: ">移除所有名单", bindings: bindings) // l10n-ignore
                try hosted(search, width: 1000, height: 560, dark: true, standsInForGlass: true) { _, host, frames in
                    let column = try #require(frames.all["palette.shortcut." + kept.rawValue])
                    #expect(abs(column.width - wanted) <= 0.5, "the column takes the merged binding: \(column), wanted \(wanted)")
                    #expect(try spread(host, in: column) > 0.2, "the row draws it")
                }
                try hosted(CommandPaletteView(session: session, bindings: bindings), width: 700, height: 520) { _, _, frames in
                    let columns = frames.all.filter { $0.key.hasPrefix("palette.shortcut.") }.values
                    try #require(!columns.isEmpty)
                    #expect(columns.allSatisfy { abs($0.width - wanted) <= 0.5 }, "one column for every row: \(columns)")
                }
                // The kept entry's own key comes first.
                let own = FlayerKeyChord(key: "j", command: true)
                bindings.bind(own, to: kept)
                try hosted(MediaSearchView(session: session, initialQuery: ">移除所有名单", bindings: bindings), width: 700, height: 560) { _, _, frames in // l10n-ignore
                    let column = try #require(frames.all["palette.shortcut." + kept.rawValue])
                    #expect(column.width < wanted - 0.5, "the kept id's binding is shown: \(column)")
                }
            }
        }
    }

    /// No command of the catalogue has a symbol; the remote scope's own two rows have one.
    @Test func theQuickSearchPreviewKeepsNoEmptyPlateForACommandWithoutASymbol() throws {
        try withSession { session in
            for (scope, hasSymbol) in [(FlayerQuickSearchScope.remote, true), (.menus, false)] {
                try hosted(QuickSearchView(session: session, initialScope: scope), width: 900, height: 600) { _, _, frames in
                    let title = try #require(frames.all["quickSearch.preview.title"], "\(scope): no preview")
                    let plate = frames.all["quickSearch.preview.plate"]
                    if hasSymbol {
                        let plate = try #require(plate, "\(scope): the plate of a row with a symbol")
                        #expect(plate.height == FlayerMetrics.previewPlateHeight && title.minY > plate.maxY, "\(plate) \(title)")
                    } else {
                        #expect(plate == nil, "an empty plate: \(String(describing: plate)), title \(title)")
                    }
                }
            }
        }
    }

    @Test func theStartPagesTilesShareOneHeightAtLargeTextInRussian() throws {
        try withSession { session in
            let state = LiveBrowserState()
            state.recentPlatformIDs = ["acfun", "bilibili", "twitch"]
            let listed = [("acfun", "Прямой эфир AcFun"), ("bilibili", "Прямой эфир Bilibili"), ("twitch", "Twitch")].map {
                FlayerLivePlatformInfo(id: $0.0, displayName: $0.1, brandColorHex: LivePlatformMatcher.info($0.0).brandColorHex)
            }
            let page = LiveBrowserStartPage(session: session, state: state, listedPlatforms: listed) { _ in }.environment(\.flayerTextScale, 1.5)
            // The narrowest tiles of the grid: three columns of the minimum width.
            let width = FlayerSpace.xxl * 2 + FlayerMetrics.liveRecentTileMinimum * 3 + FlayerMetrics.livePlatformCardGap * 2
            try hosted(page, width: width, height: 900) { _, _, frames in
                let tiles = state.recentPlatformIDs.compactMap { frames.all["live.recent." + $0] }
                try #require(tiles.count == 3)
                #expect(tiles.allSatisfy { abs($0.height - tiles[0].height) <= 0.5 }, "\(tiles)")
            }
        }
    }

    @Test func theSmartPlaylistHeadersAreFortyEightHighInEveryLanguage() throws {
        for language in FlayerL10n.Language.allCases {
            try FlayerL10n.$override.withValue(language) {
                try hosted(SmartPlaylistWindowView(data: SmartPlaylistWindowFixture.results), width: 900, height: 600) { _, _, frames in
                    let left = try #require(frames.all["smartPlaylist.sidebarHeader"])
                    let right = try #require(frames.all["smartPlaylist.header"])
                    #expect(left.height == 48 && right.height == 48, "\(language.rawValue): left \(left.height), right \(right.height)")
                }
            }
        }
    }

    @Test func theQuickSearchDrawsNoStandInSymbolForACommand() throws {
        try withSession { session in
            session.ui.options.quickSearchLeftPane = false
            session.ui.options.quickSearchRightPane = false
            try hosted(QuickSearchView(session: session, initialScope: .menus), width: 700, height: 600) { _, host, frames in
                let symbols = frames.all.filter { $0.key.hasPrefix("quickSearch.symbol.m") }
                #expect(symbols.count >= 5)
                for (key, frame) in symbols where frame.minY > 60 && frame.maxY < 400 {
                    let ink = try spread(host, in: frame)
                    #expect(ink < 0.05, "\(key) draws a symbol")
                }
            }
        }
    }

    // MARK: S8

    private func contrast(_ ink: Color, _ hex: UInt32) throws -> Double {
        let color = try #require(NSColor(ink).usingColorSpace(.sRGB))
        let value = UInt32((color.redComponent * 255).rounded()) << 16 | UInt32((color.greenComponent * 255).rounded()) << 8
            | UInt32((color.blueComponent * 255).rounded())
        let a = FlayerBrandDot.luminance(of: value), b = FlayerBrandDot.luminance(of: hex)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @Test func everyPlatformsLetterReachesFourAndAHalfToOne() throws {
        let platforms = LivePlatformMatcher.catalog.map(\.brandColorHex)
        #expect(platforms.count == 34)
        var black = 0, lowest = 21.0
        for hex in platforms + [0x687078] {
            let ink = FlayerBrandDot.glyphColor(on: hex)
            let ratio = try contrast(ink, hex)
            lowest = min(lowest, ratio)
            #expect(ratio >= 4.5, "\(String(hex, radix: 16)): \(ratio)")
            if hex != 0x687078, NSColor(ink).usingColorSpace(.sRGB)?.redComponent == 0 { black += 1 }
        }
        #expect(black == 23 && abs(lowest - 4.64) < 0.01, "black \(black), lowest \(lowest)")
    }

    private func darkest(_ pixels: [RGB]) -> CGFloat { pixels.map { max($0.r, $0.g, $0.b) }.min() ?? 1 }

    @Test func theStartPageAndTheInspectorDrawTheChosenLetterAndTheRing() throws {
        let facebook = LivePlatformMatcher.info("facebook")
        try hosted(PlatformTile(platform: facebook) {}, width: 240, height: 60) { _, host, frames in
            let dot = try #require(frames.all["live.dot.facebook"])
            #expect(try darkest(pixels(host, in: dot.insetBy(dx: 8, dy: 8))) < 0.2, "a black letter on Facebook's blue")
        }
        // Niconico's near-black dot gets the ring on a dark ground: its top edge is lighter than its fill.
        try hosted(PlatformTile(platform: LivePlatformMatcher.info("niconico")) {}, width: 240, height: 60, dark: true) { _, host, frames in
            let dot = try #require(frames.all["live.dot.niconico"])
            let edge = try pixels(host, in: CGRect(x: dot.midX - 1, y: dot.minY, width: 2, height: 1)).map(\.r).max() ?? 0
            let inner = try pixels(host, in: CGRect(x: dot.midX - 1, y: dot.minY + 4, width: 2, height: 1)).map(\.r).max() ?? 0
            #expect(edge > inner + 0.1, "no ring: edge \(edge), fill \(inner)")
        }
        try withSession { session in
            session.model.live = FlayerLiveState(platform: facebook, roomID: "1", roomTitle: "晴空物语", streamer: nil, viewerCount: nil, startedAt: nil,
                                                 variants: [], selectedVariantID: nil, lines: [], selectedLineID: nil, latencySeconds: nil,
                                                 reconnectAttempt: 0, isReconnecting: false, danmakuAvailable: false)
            try hosted(VStack(alignment: .leading, spacing: 0) { LiveTab(session: session) }.frame(maxWidth: .infinity, alignment: .leading),
                       width: 320, height: 500) { _, host, _ in
                // The header's dot is the first thing of the tab: 34 across at its leading end.
                let head = try pixels(host, in: CGRect(x: 0, y: 0, width: 34, height: 56))
                #expect(head.contains { $0.b > 0.8 && $0.r < 0.3 }, "the dot is in the sampled area")
                let letter = try pixels(host, in: CGRect(x: 11, y: 18, width: 12, height: 18))
                #expect(darkest(letter) < 0.2, "a black letter in the inspector")
                #expect(!letter.contains { $0.r > 0.9 && $0.g > 0.9 && $0.b > 0.9 }, "a white letter")
            }
        }
    }

    // MARK: S6

    @Test func theLiveBrowserHasAnEmptyUnifiedToolbarThatIsHiddenInFullScreen() throws {
        _ = NSApplication.shared
        try withSession { session in
            let controller = LiveBrowserWindowController.makeForSnapshot(session: session)
            let window = try #require(controller.window)
            defer { window.close() }
            let toolbar = try #require(window.toolbar)
            #expect(toolbar.items.isEmpty && window.toolbarStyle == .unified)
            window.layoutIfNeeded()
            let close = try #require(window.standardWindowButton(.closeButton))
            let middle = window.frame.height - close.convert(close.bounds, to: nil).midY
            #expect(abs(middle - 26) <= 0.5, "the window buttons' centre is at \(middle)")
            let zoom = try #require(window.standardWindowButton(.zoomButton))
            let end = zoom.convert(zoom.bounds, to: nil).maxX
            #expect(end <= FlayerSpace.md + FlayerMetrics.browserTrafficLightClearance, "buttons reach \(end)")
            let note = Notification(name: NSWindow.willEnterFullScreenNotification, object: window)
            controller.windowWillEnterFullScreen(note)
            #expect(!toolbar.isVisible)
            controller.windowDidExitFullScreen(note)
            #expect(toolbar.isVisible)
            controller.windowWillEnterFullScreen(note)
            controller.windowDidFailToEnterFullScreen(window)
            #expect(toolbar.isVisible)
        }
    }

    // MARK: S13, M6

    @Test func theStartPageWithRecentsStartsAtTheTopOnOneGrid() throws {
        try withSession { session in
            let state = LiveBrowserState()
            state.recentPlatformIDs = ["huya", "bilibili", "twitch", "youtube"]
            state.allPlatformsExpanded = true
            try hosted(LiveBrowserStartPage(session: session, state: state) { _ in }, width: 1000, height: 1200) { _, _, frames in
                let header = try #require(frames.all["live.recents.header"])
                #expect(abs(header.minY - FlayerSpace.xxl) <= 0.5, "32 below the toolbar, nothing above the group: \(header)")
                let large = try #require(frames.all["live.recent.huya"])
                let small = frames.all.filter { $0.key.hasPrefix("live.platform.") }.values
                let first = try #require(small.min { ($0.minY, $0.minX) < ($1.minY, $1.minX) })
                #expect(abs(large.width - first.width) <= 0.5 && abs(large.minX - first.minX) <= 0.5, "\(large) \(first)")
                #expect(Set(small.map { $0.minX.rounded() }).count == 4)
            }
            state.recentPlatformIDs = []
            try hosted(LiveBrowserStartPage(session: session, state: state) { _ in }, width: 1000, height: 1400) { _, _, frames in
                let first = try #require(frames.all.filter { $0.key.hasPrefix("live.platform.") }.values.map(\.minY).min())
                #expect(first > 150, "without recents the introduction stays: \(first)")
            }
        }
    }

    // MARK: S9

    @Test func theSmartPlaylistColumnsShareTheirHeaderAndFooterHeights() throws {
        try hosted(SmartPlaylistWindowView(data: SmartPlaylistWindowFixture.results), width: 900, height: 600) { _, _, frames in
            let left = try #require(frames.all["smartPlaylist.sidebarHeader"])
            let right = try #require(frames.all["smartPlaylist.header"])
            #expect(left.height == 48 && right.height == 48 && abs(left.minY - right.minY) <= 0.5, "\(left) \(right)")
            let footer = try #require(frames.all["smartPlaylist.sidebarFooter"])
            let status = try #require(frames.all["smartPlaylist.status"])
            #expect(footer.height == 32 && status.height == 32 && abs(footer.minY - status.minY) <= 0.5, "\(footer) \(status)")
            let scope = try #require(frames.all["smartPlaylist.scope"])
            #expect(abs(scope.minX - 18) <= 0.5, "\(scope)")
        }
    }
}
