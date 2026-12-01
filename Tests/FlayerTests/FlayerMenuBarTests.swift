import AppKit
import Foundation
import Testing
@testable import Flayer

/// The menu-bar item: its menu model (plain value, no AppKit menus), the glyph, the switch and the controller around a fake status bar.
@Suite("Flayer menu-bar item", .serialized)
@MainActor struct FlayerMenuBarTests {
    private typealias Model = FlayerStatusMenuModel

    /// 7 points per character, so the 280 point width of a title is 40 characters.
    private let measure: (String) -> CGFloat = { CGFloat($0.count) * 7 }

    private func zh<T>(_ body: () throws -> T) rethrows -> T { try FlayerL10n.$override.withValue(.zhHans) { try body() } }

    private func recents(_ count: Int) -> [Model.RecentEntry] {
        (0..<count).map { .init(url: URL(fileURLWithPath: "/Volumes/Media/Example \($0).mkv"), title: "Example \($0).mkv") }
    }

    private func build(_ input: Model.Input) -> Model { zh { Model.make(input, measure: measure) } }

    private let film = Model.Media(title: "Interstellar.mkv", isLive: false, position: 42 * 60 + 18, duration: 2 * 3600 + 49 * 60 + 3)

    private func kinds(_ model: Model) -> [Model.Kind] { model.rows.map(\.kind) }

    private func separatorsAreTidy(_ model: Model, sourceLocation: SourceLocation = #_sourceLocation) {
        var previousWasSeparator = true   // a leading separator counts as a defect too
        for entry in model.entries {
            if case .separator = entry { #expect(!previousWasSeparator, "two separators in a row, or one first", sourceLocation: sourceLocation); previousWasSeparator = true }
            else { previousWasSeparator = false }
        }
        #expect(!previousWasSeparator, "a separator last", sourceLocation: sourceLocation)
    }

    // MARK: Model: the situations

    @Test func nothingOpenShowsTheDisabledLineAndNoTransportRows() {
        let model = build(.init(media: nil, recents: recents(3)))
        #expect(kinds(model) == [.idle, .recentHeader, .recent, .recent, .recent, .openFile, .openURL, .nasBrowser, .showWindow, .settings, .quit])
        let idle = model.row(.idle)
        #expect(idle?.title == "没有正在播放的内容" && idle?.isEnabled == false && idle?.action == nil)
        #expect(model.row(.playPause) == nil && model.row(.previous) == nil && model.row(.next) == nil)
        separatorsAreTidy(model)
    }

    @Test func aVideoPlayingShowsTitlePositionAndPauseWithTheNeighbourRowsFollowingTheirState() {
        let model = build(.init(media: film, isPlaying: true, previousEnabled: false, nextEnabled: true, recents: recents(2)))
        #expect(kinds(model).prefix(4) == [.nowPlaying, .playPause, .previous, .next])
        let now = model.row(.nowPlaying)
        #expect(now?.title == "Interstellar.mkv" && now?.subtitle == "0:42:18 / 2:49:03" && now?.isEnabled == true)
        #expect(model.row(.playPause)?.title == "暂停")
        #expect(model.row(.previous)?.isEnabled == false && model.row(.next)?.isEnabled == true)
        #expect(model.row(.idle) == nil)
        separatorsAreTidy(model)
    }

    @Test func pausedOffersPlay() {
        let model = build(.init(media: film, isPlaying: false))
        #expect(model.row(.playPause)?.title == "播放")
    }

    @Test func aLiveStreamHasThePrefixAndAnElapsedTimeInsteadOfALength() {
        let live = Model.Media(title: "深夜钢琴电台 · 古典与爵士", isLive: true, position: 3731, duration: nil)
        let model = build(.init(media: live, isPlaying: true))
        let now = model.row(.nowPlaying)
        #expect(now?.title == "直播 · 深夜钢琴电台 · 古典与爵士")
        #expect(now?.subtitle == "已播放 1:02:11")
        // A live stream with a window length still reads as elapsed time.
        #expect(build(.init(media: .init(title: "x", isLive: true, position: 5, duration: 600))).row(.nowPlaying)?.subtitle == "已播放 0:00:05")
    }

    @Test func aMediaWithoutALengthShowsOnlyThePosition() {
        let media = Model.Media(title: "Stream.ts", isLive: false, position: 61, duration: nil)
        #expect(build(.init(media: media)).row(.nowPlaying)?.subtitle == "0:01:01")
    }

    @Test func withHistoryOffThereAreNoRecentItemsAndTheTitleIsHidden() {
        let model = build(.init(media: film, isPlaying: true, recordsHistory: false, recents: recents(5)))
        #expect(model.row(.recentHeader) == nil && model.recentRows.isEmpty)
        #expect(!model.rows.contains { $0.title.contains("Example") })
        let now = model.row(.nowPlaying)
        #expect(now?.title == "正在播放（标题已隐藏）")
        #expect(now?.subtitle == "0:42:18 / 2:49:03", "position and length reveal nothing about the media")
        #expect(!model.rows.contains { $0.title.contains("Interstellar") })
        separatorsAreTidy(model)
        // Nothing open, history off: no recent section either, and the menu is still tidy.
        let idle = build(.init(media: nil, recordsHistory: false, recents: recents(5)))
        #expect(kinds(idle) == [.idle, .openFile, .openURL, .nasBrowser, .showWindow, .settings, .quit])
        separatorsAreTidy(idle)
    }

    @Test func aLongTitleIsCutInTheMiddleKeepingTheEnd() {
        let title = "Interstellar.2014.2160p.UHD.BluRay.REMUX.HDR.HEVC.Atmos.TrueHD.7.1-GROUP.x265.mkv"
        let model = build(.init(media: .init(title: title, isLive: false, position: 1, duration: 2), recents: [.init(url: URL(fileURLWithPath: "/x/\(title)"), title: title)]))
        for text in [model.row(.nowPlaying)!.title, model.recentRows[0].title] {
            #expect(text.contains("…") && text.hasPrefix("Interstellar") && text.hasSuffix(".mkv"), "\(text)")
            #expect(measure(text) <= Model.titleWidth, "\(text) is \(measure(text)) wide")
            #expect(text.count > 20, "as much of the start as fits")
        }
        // A short title is untouched, and so is one exactly as wide as the limit.
        #expect(Model.truncated("Short.mkv", maxWidth: 280, measure: measure) == "Short.mkv")
        let exact = String(repeating: "a", count: 40)
        #expect(Model.truncated(exact, maxWidth: 280, measure: measure) == exact)
        // No extension: the last ten characters stay.
        let plain = String(repeating: "a", count: 60) + "0123456789"
        let cut = Model.truncated(plain, maxWidth: 280, measure: measure)
        #expect(cut.hasSuffix("…0123456789") && measure(cut) <= 280)
        // A title that cannot fit even with an empty start keeps the ellipsis and the end.
        #expect(Model.truncated(plain, maxWidth: 10, measure: measure) == "…0123456789")
    }

    @Test func theTruncationUsesTheRealMenuFontWidth() {
        let title = String(repeating: "Wide title ", count: 12) + ".mp4"
        let cut = Model.truncated(title, maxWidth: Model.titleWidth, measure: Model.menuFontWidth)
        #expect(Model.menuFontWidth(cut) <= Model.titleWidth && cut.hasSuffix(".mp4") && cut.contains("…"))
    }

    @Test(arguments: [0, 3, 9]) func theRecentSectionHoldsAtMostFiveItems(count: Int) {
        let model = build(.init(media: nil, recents: recents(count)))
        #expect(model.recentRows.count == min(count, 5))
        #expect((model.row(.recentHeader) != nil) == (count > 0), "the header comes with the first item and only then")
        #expect(model.recentRows.map(\.title) == (0..<min(count, 5)).map { "Example \($0).mkv" }, "newest first, in the order given")
        separatorsAreTidy(model)
    }

    /// Every command id the menu uses is a record of the frozen catalogue, and means what the row says.
    @Test func everyCommandTheMenuUsesExistsInTheCatalogue() throws {
        let items = recents(2)
        let model = build(.init(media: film, isPlaying: true, previousEnabled: true, nextEnabled: true, recents: items))
        let ids: [(Model.Kind, String)] = model.rows.compactMap { row in
            if case .command(let id)? = row.action { return (row.kind, id) }
            return nil
        }
        #expect(ids.map(\.0) == [.previous, .next], "the two transport rows are the only catalogue commands")
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Resources/CommandCatalog/commands.json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let commands = try #require(root["commands"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: commands.compactMap { record in (record["id"] as? String).map { ($0, record) } })
        let expected: [Model.Kind: String] = [.previous: "Play Previous Item", .next: "Play Next Item"]
        for (kind, id) in ids {
            let record = try #require(byID[id], "\(id) is not in the catalogue")
            #expect(record["titleEN"] as? String == expected[kind], "\(id) is \(record["titleEN"] ?? "?"), the row is \(kind)")
        }
        // The rows that are not commands run session functions; the recent rows open the urls they were given, the header does nothing.
        #expect(model.row(.recentHeader)?.action == nil && model.row(.recentHeader)?.isEnabled == false)
        #expect(model.recentRows.map(\.action) == items.map { .openRecent($0.url) })
        #expect(model.row(.playPause)?.action == .togglePlay && model.row(.quit)?.action == .quit)
    }

    @Test func theClockReadsHoursMinutesSeconds() {
        #expect(Model.clock(0) == "0:00:00" && Model.clock(59.9) == "0:00:59" && Model.clock(3600) == "1:00:00" && Model.clock(36_000 + 61) == "10:01:01")
        #expect(Model.clock(-1) == "--:--" && Model.clock(.infinity) == "--:--" && Model.clock(.nan) == "--:--")
    }

    @Test func theAccessibilityValueNeverCarriesTheTitle() {
        zh {
            #expect(Model.accessibilityValue(media: nil, isPlaying: false) == nil)
            #expect(Model.accessibilityValue(media: film, isPlaying: true) == "正在播放")
            #expect(Model.accessibilityValue(media: film, isPlaying: false) == "已暂停")
        }
    }

    @Test func theTextsAreTranslated() {
        FlayerL10n.$override.withValue(.en) {
            let model = Model.make(.init(media: film, isPlaying: true, recordsHistory: false, recents: recents(1)), measure: measure)
            #expect(model.row(.quit)?.title == "Quit Flayer" && model.row(.settings)?.title == "Settings…")
            #expect(model.row(.showWindow)?.title == "Show Flayer Window" && model.row(.nowPlaying)?.title == "Playing (title hidden)")
            #expect(Model.make(.init(media: nil), measure: measure).row(.idle)?.title == "Nothing Playing")
        }
    }

    // MARK: Glyph

    @Test func theGlyphIsAnEighteenPointTemplate() throws {
        let image = FlayerMenuBarGlyph.image()
        #expect(image.size == NSSize(width: 18, height: 18) && FlayerMenuBarGlyph.size == image.size)
        #expect(image.isTemplate)
        for scale in [1, 2] {
            let side = 18 * scale
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = NSSize(width: 18, height: 18)   // 2x: 36 pixels for 18 points
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            NSGraphicsContext.restoreGraphicsState()
            func alpha(_ x: Double, _ y: Double) -> CGFloat { rep.colorAt(x: Int(x * Double(scale)), y: Int(y * Double(scale)))?.alphaComponent ?? -1 }
            // y is down: the left band, the bottom band and the curl are drawn; the corners and the inside of the triangle are clear.
            #expect(alpha(4.25, 10) > 0.99, "left band at \(scale)x")
            #expect(alpha(9.5, 13.1) > 0.5, "lower edge at \(scale)x")
            #expect(alpha(6.5, 2.2) > 0.5, "the curled end at \(scale)x")
            #expect(alpha(0.5, 0.5) == 0 && alpha(17.5, 0.5) == 0 && alpha(17.5, 17.5) == 0 && alpha(0.5, 17.5) == 0, "corners at \(scale)x")
            #expect(alpha(8, 9.75) == 0, "inside the triangle at \(scale)x")
            // Black only: a template carries no colour.
            let probe = try #require(rep.colorAt(x: 4 * scale + 1, y: 10 * scale))
            #expect(probe.redComponent == 0 && probe.greenComponent == 0 && probe.blueComponent == 0)
        }
    }

    /// The glyph drawn into a bitmap `scale` pixels per point; y is down, as in the design.
    private func glyphBitmap(scale: Int) throws -> NSBitmapImageRep {
        let side = 18 * scale
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: 18, height: 18)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        FlayerMenuBarGlyph.image().draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    @Test(arguments: [1, 2]) func theVerticalBandCoversWholePixels(scale: Int) throws {
        let rep = try glyphBitmap(scale: scale)
        func alpha(_ x: Double, _ y: Double) -> CGFloat { rep.colorAt(x: Int(x * Double(scale)), y: Int(y * Double(scale)))?.alphaComponent ?? -1 }
        // The band is x 3-5 pt: its edge pixels are fully covered or fully clear, nothing in between (y 8-14 is below the diagonals' joins).
        for y in stride(from: 9.0, through: 14.0, by: 1.0) {
            #expect(alpha(3.0 + 0.5 / Double(scale), y) > 0.99, "first covered column at \(scale)x, y \(y)")
            #expect(alpha(5.0 - 0.5 / Double(scale), y) > 0.99, "last covered column at \(scale)x, y \(y)")
            #expect(alpha(3.0 - 0.5 / Double(scale), y) == 0, "clear column left of the band at \(scale)x, y \(y)")
        }
    }

    @Test func theLeftContourRisesIntoTheCurlWithoutABump() throws {
        let rep = try glyphBitmap(scale: 8)
        func alpha(_ x: Double, _ y: Double) -> CGFloat { rep.colorAt(x: Int(x * 8), y: Int(y * 8))?.alphaComponent ?? -1 }
        // The earlier drawing had a round join at (4, 4) that stuck out left of the curl (x 3.0 at y 4): that spot must be clear.
        #expect(alpha(3.1, 4.0) == 0 && alpha(3.1, 3.5) == 0 && alpha(3.2, 3.2) == 0, "no join sticking out beside the curl")
        // The band itself runs up to the curl's base.
        #expect(alpha(3.1, 7.0) > 0.99 && alpha(3.1, 6.8) > 0.99)
        // No seam or hairline where the vertical band rises into the curl at (3.0, 6.6): pixels right inside the left edge
        // (and along the former join line) must be completely opaque at 8x (144 pt).
        for y in stride(from: 6.625, through: 7.0, by: 0.125) {
            #expect(alpha(3.0625, y) > 0.99, "leftmost band column hairline at y \(y)")
        }
        for y in stride(from: 6.25, through: 6.875, by: 0.125) {
            #expect(alpha(3.1875, y) > 0.99, "interior hairline beside (3.0, 6.6) at y \(y)")
        }
        for x in stride(from: 3.2, through: 4.8, by: 0.2) {
            let y = 6.6 - 0.575 * (x - 3.0)
            #expect(alpha(x, y) > 0.99 && alpha(x, y - 0.1) > 0.99, "seam at x \(x)")
        }
        // The outline is smooth: going down from the tip the leftmost covered x never moves right, and each 0.5 pt step moves it
        // by less than 0.9 pt (a step or bump of the join would show as a jump or a reversal).
        var previous: Double?
        for y in stride(from: 1.5, through: 7.0, by: 0.5) {
            guard let left = stride(from: 0.0, through: 9.0, by: 1.0 / 8).first(where: { alpha($0, y) > 0.5 }) else { continue }
            if let previous { #expect(left <= previous + 0.001 && previous - left < 0.9, "left edge at y \(y): \(previous) -> \(left)") }
            previous = left
        }
    }

    // MARK: Preference

    @Test func theSwitchIsOnByDefaultAndDecodesTolerantly() throws {
        #expect(FlayerPreferences().showMenuBarItem)
        let decode = { (json: String) throws -> FlayerPreferences in try JSONDecoder().decode(FlayerPreferences.self, from: Data(json.utf8)) }
        #expect(try decode("{}").showMenuBarItem, "a file from before the switch")
        #expect(try decode(#"{"showMenuBarItem": false}"#).showMenuBarItem == false)
        #expect(try decode(#"{"showMenuBarItem": "no"}"#).showMenuBarItem, "a wrong type falls back to the default")
        var off = FlayerPreferences(); off.showMenuBarItem = false
        let back = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(off))
        #expect(back.showMenuBarItem == false)
    }

    @Test func theGeneralPaneSearchFindsTheMenuBar() {
        for query in ["菜单栏", "menu bar", "状态栏"] { #expect(FlayerSettingsPane.matching(query).contains(.general), "\(query)") }
    }

    // MARK: Controller

    private final class FakeHandle: FlayerStatusItemHandle {
        var image: NSImage?; var label: String?; var menu: NSMenu?; var value: String??; var removed = false
        var onHidden: (@MainActor () -> Void)?
        func configure(image: NSImage, label: String, menu: NSMenu) { self.image = image; self.label = label; self.menu = menu }
        func setAccessibilityValue(_ value: String?) { self.value = .some(value) }
        func remove() { removed = true }
    }

    private final class FakeBar: FlayerStatusBarProviding {
        var items: [FakeHandle] = []
        func addItem() -> FlayerStatusItemHandle { let item = FakeHandle(); items.append(item); return item }
    }

    @MainActor private struct Rig {
        let session: FlayerSession, store: FlayerPreferencesStore, bar: FakeBar, folder: URL
        var coordinator: PlaybackCoordinator { session.controller }
    }

    private func makeRig() throws -> Rig {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MenuBar-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        return Rig(session: FlayerSession(controller: coordinator), store: store, bar: FakeBar(), folder: folder)
    }

    private func controller(_ rig: Rig, allowed: Bool = true, bringForward: @escaping () -> Void = {}, activate: @escaping () -> Void = {},
                            terminate: @escaping () -> Void = {}, fileExists: @escaping (URL) -> Bool = { _ in true },
                            volumes: @escaping () -> [FlayerRecentFiles.Volume] = { [] },
                            actions: FlayerStatusItemActions? = nil) -> FlayerStatusItemController {
        FlayerStatusItemController(session: rig.session, preferences: rig.store, statusBar: rig.bar, allowed: allowed,
                                   bringForward: bringForward, activate: activate, terminate: terminate, fileExists: fileExists,
                                   volumes: volumes, actions: actions)
    }

    /// Polls (bounded, no fixed wait) until the condition holds; a change made on the main actor reaches the observer on a later turn.
    private func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "gave up waiting for: \(what)", sourceLocation: sourceLocation)
    }

    /// Everything a menu item can show or carry, as one text per field.
    private func fields(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { item -> [String] in
            [item.title, item.subtitle ?? "", item.toolTip ?? "", item.attributedTitle?.string ?? "", item.representedObject.map { String(describing: $0) } ?? ""]
        }
    }

    private final class Log { var events: [String] = []; func add(_ event: String) { events.append(event) } }

    private func recordingActions(_ log: Log) -> FlayerStatusItemActions {
        .init(togglePlay: { log.add("togglePlay") }, command: { log.add("command \($0)") }, open: { log.add("open \($0.lastPathComponent)") },
              openFile: { log.add("openFile") }, openURL: { log.add("openURL") }, nasBrowser: { log.add("nasBrowser") }, settings: { log.add("settings") })
    }

    private func open(_ rig: Rig, title: String = "Alpine Trail", live: Bool = false, playing: Bool = true) {
        rig.session.model.phase = playing ? .playing : .paused
        rig.session.model.position = 125
        rig.session.model.duration = live ? nil : 2650
        rig.session.model.media = FlayerMediaInfo(title: title, sourceURL: rig.folder.appendingPathComponent("clip.mkv"), isLive: live, engine: .mpv, renderer: "Test")
    }

    private func addRecents(_ rig: Rig, count: Int, base: URL? = nil, firstIndex: Int = 0, namePrefix: String = "recent") throws -> [URL] {
        var urls: [URL] = []
        for index in firstIndex..<(firstIndex + count) {
            let url = (base ?? rig.folder).appendingPathComponent("\(namePrefix)-\(index).mkv")
            urls.append(url)
            rig.coordinator.library.noteOpened(source: MediaSource(url: url, kind: .file))
            let id = try #require(rig.coordinator.library.item(for: url)?.id)
            _ = try rig.coordinator.library.database?.run("UPDATE media SET last_played = ? WHERE id = ?", [.real(1_700_000_000 + Double(index) * 60), .integer(id)])
        }
        return urls
    }

    @Test func theItemFollowsTheSwitchAndIsATemplateWithALabel() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.apply()
        #expect(item.isInstalled && rig.bar.items.count == 1)
        let handle = try #require(rig.bar.items.first)
        #expect(handle.image?.isTemplate == true && handle.image?.size == NSSize(width: 18, height: 18))
        #expect(handle.label == "Flayer")
        #expect(handle.menu?.delegate === item)
        item.apply()
        #expect(rig.bar.items.count == 1, "applying again adds nothing")

        rig.store.value.showMenuBarItem = false
        item.apply()
        #expect(!item.isInstalled && handle.removed)
        rig.store.value.showMenuBarItem = true
        item.apply()
        #expect(item.isInstalled && rig.bar.items.count == 2 && rig.bar.items[1].removed == false)
        item.stop()
        #expect(!item.isInstalled && rig.bar.items[1].removed)
    }

    @Test func startReadsTheSwitchAtOnceAndAnOffSwitchMakesNoItem() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        rig.store.value.showMenuBarItem = false
        let item = controller(rig)
        item.start()
        #expect(!item.isInstalled && rig.bar.items.isEmpty)
        item.stop()
        let on = try makeRig(); defer { try? FileManager.default.removeItem(at: on.folder) }
        let started = controller(on)
        started.start()
        #expect(started.isInstalled && on.bar.items.count == 1)
        started.stop()
    }

    @Test func noItemIsMadeInSnapshotOrUITestRuns() throws {
        #expect(FlayerStatusItemPolicy.isAllowed(isUITest: false, isSnapshot: false))
        #expect(!FlayerStatusItemPolicy.isAllowed(isUITest: true, isSnapshot: false))
        #expect(!FlayerStatusItemPolicy.isAllowed(isUITest: false, isSnapshot: true))
        #expect(!FlayerStatusItemPolicy.isAllowed(isUITest: true, isSnapshot: true))
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig, allowed: false)
        item.start(); item.apply()
        #expect(!item.isInstalled && rig.bar.items.isEmpty, "the switch is on, the environment says no")
        item.stop()
        // The snapshot renderer is recognised from the command line the same way main.swift does it.
        #expect(FlayerRenderUI.handles(["Flayer", "--render-ui"]) && !FlayerRenderUI.handles(["Flayer"]))
    }

    @Test func theAccessibilityValueFollowsThePlaybackStateAndNeverTheTitle() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        try zh {
            item.apply()
            let handle = try #require(rig.bar.items.first)
            #expect(handle.value == .some(nil), "idle: no value")
            open(rig, title: "Secret Title")
            item.apply()
            #expect(handle.value == .some("正在播放"))
            open(rig, title: "Secret Title", playing: false)
            item.apply()
            #expect(handle.value == .some("已暂停"))
            #expect(handle.label == "Flayer" && !(handle.value.flatMap { $0 } ?? "").contains("Secret"))
        }
        item.stop()
    }

    @Test func theMenuIsBuiltFromTheStateEachTimeItOpens() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.apply()
        let menu = try #require(rig.bar.items.first?.menu)
        zh {
            item.menuNeedsUpdate(menu)
            #expect(menu.items.first?.title == "没有正在播放的内容" && menu.items.first?.isEnabled == false)
            #expect(menu.items.last?.title == "退出 Flayer")
            let idleCount = menu.items.count

            open(rig, title: "Alpine Trail")
            item.menuNeedsUpdate(menu)
            #expect(menu.items.first?.title == "Alpine Trail")
            #expect(menu.items.first?.subtitle == "0:02:05 / 0:44:10")
            #expect(menu.items[1].title == "暂停")
            #expect(menu.items.count == idleCount + 3, "the three transport rows came in")

            open(rig, title: "Alpine Trail", playing: false)
            item.menuNeedsUpdate(menu)
            #expect(menu.items[1].title == "播放")

            rig.session.model.media = nil
            rig.session.model.phase = .idle
            item.menuNeedsUpdate(menu)
            #expect(menu.items.count == idleCount, "closing the media takes the rows out again")
        }
        item.stop()
    }

    @Test func recentItemsComeFromTheLibraryOnlyWhileHistoryIsOnAndSkipMissingFiles() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let urls = try addRecents(rig, count: 8)
        let missing = urls[7]   // the newest
        let item = controller(rig, fileExists: { $0 != missing })
        rig.store.value.persistHistory = true
        var input = item.menuInput()
        #expect(input.recordsHistory && input.recents.count == 5)
        #expect(input.recents.map(\.url) == [urls[6], urls[5], urls[4], urls[3], urls[2]], "newest first, the missing file skipped, five shown")
        #expect(input.recents.first?.title == "recent-6", "the library title")

        rig.store.value.persistHistory = false
        input = item.menuInput()
        #expect(!input.recordsHistory && input.recents.isEmpty, "the library is not read for the menu")
        zh {
            let model = Model.make(input, measure: measure)
            #expect(model.row(.recentHeader) == nil)
        }
    }

    @Test func titlesAreHiddenInTheMenuWhileHistoryIsOff() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.apply()
        let menu = try #require(rig.bar.items.first?.menu)
        rig.store.value.persistHistory = false
        open(rig, title: "Secret Title")
        zh {
            item.menuNeedsUpdate(menu)
            #expect(menu.items.first?.title == "正在播放（标题已隐藏）")
            #expect(!menu.items.contains { $0.title.contains("Secret") })
        }
        item.stop()
    }

    @Test func everyRowRunsItsActionAndWindowRowsComeForwardFirst() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let log = Log()
        let item = controller(rig, bringForward: { log.add("forward") }, activate: { log.add("activate") }, terminate: { log.add("terminate") },
                              actions: recordingActions(log))
        let url = URL(fileURLWithPath: "/Volumes/Media/Example.mkv")
        for action: Model.Action in [.togglePlay, .command("flayer.menu.101_0_9_2"), .openRecent(url), .openFile, .openURL, .nasBrowser,
                                     .showWindow, .settings, .quit] {
            item.perform(action)
        }
        #expect(log.events == [
            "togglePlay", "command flayer.menu.101_0_9_2",
            "forward", "open Example.mkv", "forward", "openFile", "forward", "openURL", "forward", "nasBrowser",
            "forward", "forward", "settings", "terminate",
        ], "\(log.events)")
    }

    @Test func quitComesForwardFirstWhenThePlayingConfirmationWillShow() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let log = Log()
        let item = controller(rig, activate: { log.add("activate") }, terminate: { log.add("terminate") })
        rig.store.value.confirmQuitWhilePlaying = true
        item.perform(.quit)
        #expect(log.events == ["terminate"], "nothing plays: no question, no need to come forward")
        open(rig)
        #expect(rig.session.isPlaybackRunning)
        log.events = []
        item.perform(.quit)
        #expect(log.events == ["activate", "terminate"], "activate before the quit confirmation can appear")
        rig.store.value.confirmQuitWhilePlaying = false
        log.events = []
        item.perform(.quit)
        #expect(log.events == ["terminate"], "the confirmation is off")
    }

    @Test func theLiveActionsToggleThePlaybackStateThroughTheSession() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        // A load in progress shows what the person wants to happen (the same state the play/pause control reads), so the toggle can be
        // seen without an engine: play wants playback, the row pauses it, the row plays it again.
        open(rig, playing: false)
        rig.session.model.phase = .loading
        rig.coordinator.play()
        #expect(rig.session.isPlaying)
        item.perform(.togglePlay)
        #expect(!rig.session.isPlaying, "a running playback pauses")
        item.perform(.togglePlay)
        #expect(rig.session.isPlaying, "and plays again")
        item.perform(.nasBrowser)
        #expect(rig.session.ui.overlay == .nasBrowser)
    }

    @Test func aWindowMinimisedToTheDockComesBackBeforeItIsOrderedFront() {
        final class FakeWindow: FlayerRaisableWindow {
            var isMiniaturized: Bool
            var calls: [String] = []
            init(miniaturized: Bool) { isMiniaturized = miniaturized }
            func deminiaturize(_ sender: Any?) { calls.append("deminiaturize"); isMiniaturized = false }
            func makeKeyAndOrderFront(_ sender: Any?) { calls.append("orderFront") }
        }
        let minimised = FakeWindow(miniaturized: true), shown = FakeWindow(miniaturized: false)
        FlayerWindowRaise.raise(minimised)
        FlayerWindowRaise.raise(shown)
        FlayerWindowRaise.raise(nil)
        #expect(minimised.calls == ["deminiaturize", "orderFront"] && shown.calls == ["orderFront"])
    }

    // MARK: Observation loop, clock, leaks

    @Test func theLoopAddsAndRemovesTheItemAndKeepsTheAccessibilityValueCurrent() async throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.start()
        #expect(item.isInstalled && rig.bar.items.count == 1)
        let first = rig.bar.items[0]

        rig.store.value.showMenuBarItem = false
        await eventually("the item is removed after the switch goes off") { !item.isInstalled && first.removed }
        rig.store.value.showMenuBarItem = true
        await eventually("the item is added again after the switch goes on") { item.isInstalled && rig.bar.items.count == 2 }
        guard rig.bar.items.count > 1 else { item.stop(); return }
        let second = rig.bar.items[1]

        open(rig, title: "Secret Title", playing: true)
        await eventually("the value says playing") { second.value == .some(FL("正在播放")) }
        rig.session.model.phase = .paused
        await eventually("the value says paused after a pause") { second.value == .some(FL("已暂停")) }
        rig.session.model.phase = .playing
        await eventually("the value says playing after play") { second.value == .some(FL("正在播放")) }
        rig.session.model.media = nil
        rig.session.model.phase = .idle
        await eventually("no value once nothing is open") { second.value == .some(nil) }
        #expect(!(second.value.flatMap { $0 } ?? "").contains("Secret"))
        item.stop()
        #expect(!item.isInstalled && second.removed)
    }

    @Test func removingTheItemThroughTheSystemTurnsTheSwitchOff() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.apply()
        let handle = try #require(rig.bar.items.first)
        #expect(rig.store.value.showMenuBarItem && handle.onHidden != nil)
        handle.onHidden?()
        #expect(!rig.store.value.showMenuBarItem, "the switch never says on while nothing is shown")
        #expect(!item.isInstalled && handle.removed)
        // Turning it on again makes a new item.
        rig.store.value.showMenuBarItem = true
        item.apply()
        #expect(item.isInstalled && rig.bar.items.count == 2)
        item.stop()
    }

    @Test func theClockRunsOnlyWhileAnOpenMenuHasAPositionLine() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.apply()
        let menu = try #require(rig.bar.items.first?.menu)
        // Nothing open: no position row, so no timer.
        item.menuNeedsUpdate(menu); item.menuWillOpen(menu)
        #expect(!item.isClockRunning)
        item.menuDidClose(menu)
        // Media open: the timer runs while the menu is open and stops when it closes.
        open(rig)
        item.menuNeedsUpdate(menu); item.menuWillOpen(menu)
        #expect(item.isClockRunning)
        item.menuDidClose(menu)
        #expect(!item.isClockRunning)
        // Opening twice does not leave a second timer; removing the item stops it.
        item.menuWillOpen(menu); item.menuWillOpen(menu)
        #expect(item.isClockRunning)
        rig.store.value.showMenuBarItem = false
        item.apply()
        #expect(!item.isClockRunning)
        item.stop()
    }

    @Test func theClockRefreshesThePositionLineAndNeverTheTitle() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        let item = controller(rig)
        item.apply()
        let menu = try #require(rig.bar.items.first?.menu)
        rig.store.value.persistHistory = false
        open(rig, title: "Secret One")
        zh {
            item.menuNeedsUpdate(menu); item.menuWillOpen(menu)
            #expect(menu.items.first?.subtitle == "0:02:05 / 0:44:10")
            // The title arrives or changes while the menu is open, then a second passes.
            open(rig, title: "Secret Two")
            rig.session.model.position = 200
            item.refreshPosition()
            #expect(menu.items.first?.subtitle == "0:03:20 / 0:44:10", "the position line counts on")
            #expect(!fields(menu).contains { $0.contains("Secret") }, "no title appears after a refresh with history off")
        }
        item.menuDidClose(menu)
        item.stop()
    }

    @Test func noFieldOfTheRealMenuCarriesATitleOrARecentItemWhileHistoryIsOff() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        _ = try addRecents(rig, count: 3, namePrefix: "SecretRecent")
        let item = controller(rig)
        item.apply()
        let menu = try #require(rig.bar.items.first?.menu)
        rig.store.value.persistHistory = false
        for (title, live) in [("Secret Title", false), ("Secret Live Room", true)] {
            open(rig, title: title, live: live)
            zh {
                item.menuNeedsUpdate(menu)
                let all = fields(menu)
                #expect(!all.contains { $0.contains("Secret") }, "live \(live): \(all.filter { $0.contains("Secret") })")
                #expect(menu.items.first?.title == "正在播放（标题已隐藏）", "live \(live): no live prefix either")
                #expect(!menu.items.contains { $0.title == "最近播放" || $0.title.contains("SecretRecent") }, "no recent section through the controller")
                #expect(menu.items.compactMap { $0.representedObject }.allSatisfy { !String(describing: $0).contains("SecretRecent") })
            }
        }
        // Switched on again, the same library shows its recent items (the check is not just an empty library).
        rig.store.value.persistHistory = true
        zh {
            item.menuNeedsUpdate(menu)
            #expect(menu.items.contains { $0.title.contains("SecretRecent") })
        }
        item.stop()
    }

    // MARK: Recent items

    @Test func recentItemsOnAnUnmountedVolumeAreSkippedWithoutTouchingTheFileSystemAndFiveStillShow() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        // 30 newer items on a volume that is not mounted, 2 on a network volume, 6 older local ones.
        _ = try addRecents(rig, count: 6, firstIndex: 0, namePrefix: "local")
        let network = try addRecents(rig, count: 2, base: URL(fileURLWithPath: "/Volumes/Nas/Films"), firstIndex: 100, namePrefix: "nas")
        _ = try addRecents(rig, count: 30, base: URL(fileURLWithPath: "/Volumes/Gone/Films"), firstIndex: 200, namePrefix: "gone")
        var statted: [String] = []
        let item = controller(rig, fileExists: { statted.append($0.path); return true },
                              volumes: { [.init(root: "/Volumes/Nas", isLocal: false), .init(root: "/", isLocal: true)] })
        rig.store.value.persistHistory = true
        let input = item.menuInput()
        #expect(input.recents.count == 5, "five usable items although the 30 newest are gone")
        #expect(input.recents.prefix(2).map(\.url).sorted { $0.path < $1.path } == network.sorted { $0.path < $1.path }, "the newest usable ones are the two on the network volume")
        #expect(!statted.contains { $0.hasPrefix("/Volumes/") }, "no stat on a volume that is not mounted or not local: \(statted)")
        #expect(statted.count == 3, "only the local files were asked")
    }

    @Test func theListIsReadFurtherUntilFiveUsableItemsOrTheListEnds() throws {
        let rig = try makeRig(); defer { try? FileManager.default.removeItem(at: rig.folder) }
        // 60 items, the 40 newest missing (past the first page of 25), 20 older present; then only 3 present in total.
        let urls = try addRecents(rig, count: 60, namePrefix: "item")
        let missing = Set(urls.suffix(40))
        let item = controller(rig, fileExists: { !missing.contains($0) })
        rig.store.value.persistHistory = true
        #expect(item.menuInput().recents.count == 5)
        let few = controller(rig, fileExists: { url in urls.prefix(3).contains(url) })
        #expect(few.menuInput().recents.count == 3, "the list ends: what there is")
    }

    @Test func aMissingNetworkVolumeRuleKeepsLocalAndRemoteAddresses() {
        let volumes = [FlayerRecentFiles.Volume(root: "/Volumes/Nas", isLocal: false), .init(root: "/Volumes/Disk", isLocal: true), .init(root: "/", isLocal: true)]
        var asked: [String] = []
        let exists: (URL) -> Bool = { asked.append($0.path); return false }
        #expect(FlayerRecentFiles.isAvailable(URL(string: "https://example.com/a.mkv")!, volumes: volumes, exists: exists), "an address is not a file")
        #expect(FlayerRecentFiles.isAvailable(URL(fileURLWithPath: "/Volumes/Nas/a.mkv"), volumes: volumes, exists: exists), "network: kept, not asked")
        #expect(!FlayerRecentFiles.isAvailable(URL(fileURLWithPath: "/Volumes/Other/a.mkv"), volumes: volumes, exists: exists), "not mounted: dropped, not asked")
        #expect(asked.isEmpty)
        #expect(!FlayerRecentFiles.isAvailable(URL(fileURLWithPath: "/Volumes/Disk/a.mkv"), volumes: volumes, exists: exists), "local volume: asked, and gone")
        #expect(!FlayerRecentFiles.isAvailable(URL(fileURLWithPath: "/home/example/a.mkv"), volumes: volumes, exists: exists))
        #expect(asked == ["/Volumes/Disk/a.mkv", "/home/example/a.mkv"])
    }

    @Test func aRecentRowAlwaysHasAReadableTitle() {
        let title = FlayerRecentFiles.title
        #expect(title(URL(fileURLWithPath: "/x/Film.mkv"), "") == "Film.mkv")
        #expect(title(URL(fileURLWithPath: "/x/Film.mkv"), "  ") == "Film.mkv")
        #expect(title(URL(fileURLWithPath: "/x/Film.mkv"), "Library Title") == "Library Title")
        #expect(title(URL(string: "https://example.com")!, "") == "example.com", "no file name: the host, not a blank row")
        #expect(title(URL(string: "https://example.com/")!, "") == "example.com", "the path component of a bare host is \"/\"")
        #expect(title(URL(string: "https://example.com/?token=secret-value")!, "") == "example.com", "host only, never query tokens")
        #expect(title(URL(fileURLWithPath: "/"), "") == FL("未命名"), "hostless/nameless URL uses localized placeholder, never empty or raw URL")
        #expect(title(URL(string: "custom:?token=secret-value")!, "") == FL("未命名"), "no host: uses localized placeholder, never exposes query token")
    }

    @Test func displaySanitizerStripsBidiAndControlCharactersInMenusAndRecents() {
        // priv:N2 / behaviour:F2-F4: bidi overrides/isolates and C0/C1/DEL control scalars are stripped,
        // while directional marks (LRM/RLM/ALM) and ZWJ/ZWNJ stay intact and empty results use the placeholder.
        let evil = "Safe\u{202E}gpj.mkv\u{2066}\u{0007}\u{001B}\u{0085}Line2\u{2069}"
        let cleaned = FlayerDisplayText.sanitized(evil)
        #expect(cleaned == "Safegpj.mkv Line2")
        let media = FlayerStatusMenuModel.Media(title: evil, isLive: false, position: 10, duration: 60)
        let shown = FlayerStatusMenuModel.nowPlayingTitle(media, recordsHistory: true, measure: { _ in 10 })
        #expect(shown == "Safegpj.mkv Line2")
        let recent = FlayerRecentFiles.title(url: URL(fileURLWithPath: "/tmp/x.mkv"), libraryTitle: evil)
        #expect(recent == "Safegpj.mkv Line2")

        // A title containing only stripped bidi/control scalars falls back to the localized placeholder, never "".
        let onlyOverrides = "\u{202E}\u{2066}\u{0007}\n"
        let emptyMedia = FlayerStatusMenuModel.Media(title: onlyOverrides, isLive: false, position: 10, duration: 60)
        #expect(FlayerStatusMenuModel.nowPlayingTitle(emptyMedia, recordsHistory: true, measure: { _ in 10 }) == FL("未命名"))
        #expect(FlayerRecentFiles.title(url: URL(fileURLWithPath: "/"), libraryTitle: onlyOverrides) == FL("未命名"))

        // An all-stripped live title shows the localized placeholder after the live prefix, never a dangling prefix.
        let emptyLive = FlayerStatusMenuModel.Media(title: onlyOverrides, isLive: true, position: 10, duration: nil)
        #expect(FlayerStatusMenuModel.nowPlayingTitle(emptyLive, recordsHistory: true, measure: { _ in 10 }) == FL("直播 · \(FL("未命名"))"))
        FlayerL10n.$override.withValue(.en) {
            #expect(FlayerStatusMenuModel.nowPlayingTitle(emptyLive, recordsHistory: true, measure: { _ in 10 }) == "Live · Untitled")
        }
    }

    @Test func menuBarDriveBrowserRowOpensPageWhenIdleAndPanelOverVideo() async throws {
        // tog:S1: the menu-bar row uses session.presentDriveBrowser(), matching ⇧⌘N and the sidebar.
        let rig = try makeRig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let actions = FlayerStatusItemActions.live(session: rig.session)

        // Idle (no media): opens the page of the home column, not the overlay panel.
        rig.session.ui.overlay = .none
        rig.session.ui.navigation.select(.home)
        actions.nasBrowser()
        #expect(rig.session.ui.navigation.route == .drives)
        #expect(rig.session.ui.overlay == .none)

        // With media open: opens the panel overlay over the video.
        rig.session.model.media = FlayerMediaInfo(title: "Clip", sourceURL: URL(fileURLWithPath: "/tmp/clip.mkv"),
                                                  isLive: false, engine: .mpv, renderer: "Test")
        rig.session.model.phase = .playing
        actions.nasBrowser()
        #expect(rig.session.ui.overlay == .nasBrowser)
        await rig.coordinator.shutdown()
    }

    @Test func mountedVolumesReadsNonBlockingMountFlagsAndSeparatesLocalFromNetwork() {
        func fakeMount(path: String, flags: UInt32) -> statfs {
            var entry = statfs()
            entry.f_flags = flags
            withUnsafeMutablePointer(to: &entry.f_mntonname) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { destination in
                    _ = path.withCString { strncpy(destination, $0, Int(MAXPATHLEN) - 1) }
                }
            }
            return entry
        }
        let parsed = FlayerRecentFiles.volumes(from: [
            fakeMount(path: "/", flags: UInt32(MNT_LOCAL)),
            fakeMount(path: "/Volumes/Media/", flags: UInt32(MNT_LOCAL)),
            fakeMount(path: "/Volumes/Nas", flags: 0),
            fakeMount(path: "", flags: UInt32(MNT_LOCAL)),
        ])
        #expect(parsed == [
            .init(root: "/", isLocal: true),
            .init(root: "/Volumes/Media", isLocal: true),
            .init(root: "/Volumes/Nas", isLocal: false),
        ])
        let live = FlayerRecentFiles.mountedVolumes()
        #expect(live.contains(.init(root: "/", isLocal: true)), "getfsstat(MNT_NOWAIT) includes the root mount as local")
    }
}
