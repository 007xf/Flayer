import AppKit
import SwiftUI
import Testing
import WebKit
@testable import Flayer

/// Faults found in the review of the tool windows: each case is red without its fix.
@Suite("Room tool window fixes", .serialized)
@MainActor struct RoomToolWindowFixTests {
    // MARK: Web pages

    private static func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    private func session(_ root: URL) throws -> (FlayerSession, MediaLibrary) {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json")), library: library)
        return (FlayerSession(controller: controller), library)
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        ((view as? WKWebView).map { [$0] } ?? []) + view.subviews.flatMap { webViews(in: $0) }
    }

    @Test("The web page of the live browser follows the system, and stops following once the window is closed")
    func liveBrowserPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (session, library) = try session(root)
        let before = NSApp.appearance
        defer { NSApp.appearance = before; library.close(); try? FileManager.default.removeItem(at: root) }
        NSApp.appearance = NSAppearance(named: .aqua)
        let browser = LiveBrowserWindowController.makeForSnapshot(session: session)
        browser.load(try #require(URL(string: "about:blank")))
        let window = try #require(browser.window)
        let content = try #require(window.contentView)
        let page = try #require(Self.webViews(in: content).first)
        #expect(Self.isDark(window.effectiveAppearance), "the window itself is the room's")
        #expect(!Self.isDark(page.effectiveAppearance), "a page under a light system is told it is dark")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        #expect(Self.isDark(page.effectiveAppearance))
        browser.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        NSApp.appearance = NSAppearance(named: .aqua)
        #expect(Self.isDark(page.effectiveAppearance), "a closed window still listens")
        // Opened again the way the app opens it, out of sight.
        browser.shouldCascadeWindows = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        defer { window.close() }
        browser.showWindow(nil)
        #expect(!Self.isDark(page.effectiveAppearance), "opened again, the page follows again")
    }

    @Test("The web page of the sign-in window follows the system")
    func signInPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (session, library) = try session(root)
        let before = NSApp.appearance
        defer { NSApp.appearance = before; library.close(); try? FileManager.default.removeItem(at: root) }
        NSApp.appearance = NSAppearance(named: .aqua)
        let platform = try #require(LoginPlatforms.all.first)
        let (controller, page) = FlayerLoginWindowController.makeUnstarted(platform: platform, session: session)
        let window = try #require(controller.window)
        window.contentView?.addSubview(page)
        #expect(Self.isDark(window.effectiveAppearance))
        #expect(!Self.isDark(page.effectiveAppearance))
        NSApp.appearance = NSAppearance(named: .darkAqua)
        #expect(Self.isDark(page.effectiveAppearance))
        withExtendedLifetime(controller) {}
    }

    // MARK: Offscreen windows

    /// Says whether it can be seen as the test decides.
    private final class CoverableWindow: NSWindow {
        var covered = false
        override var occlusionState: NSWindow.OcclusionState { covered ? [] : .visible }
        func setCovered(_ next: Bool) {
            covered = next
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private func window(_ view: some View, width: CGFloat, height: CGFloat) -> (CoverableWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let root = AnyView(view.frame(width: width, height: height)
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            .environment(\.flayerTextScale, 1)
            .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: false, increaseContrast: false)))
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = CoverableWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func bitmap(_ host: NSView) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func colour(_ host: NSView, x: CGFloat, y: CGFloat) throws -> NSColor {
        let rep = try bitmap(host)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        return try #require(rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(600)) }

    // MARK: The ground

    nonisolated private static func plain(_ red: CGFloat, _ green: CGFloat) -> CGImage {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return context.makeImage()!
    }

    @Test("A window that was uncovered keeps what it then showed, not an older film")
    func heldGround() async throws {
        let stage = RoomStage()
        stage.makesInPlace = true
        // The width stands for the film: each new geometry is a new ground.
        stage.maker = { _, _, geometry in
            let image = geometry.size.width < 500 ? Self.plain(0.8, 0) : Self.plain(0, 0.8)
            return RoomGround(soft: image, clear: image, ink: .empty(dark: true), geometry: geometry, kind: .none)
        }
        func film(_ width: CGFloat) { stage.setGeometry(RoomGeometry(size: CGSize(width: width, height: 300), contentX: 0, dark: true)) }
        stage.show(.empty)
        film(400)
        let (window, host) = window(RoomToolGround(stage: stage), width: 200, height: 150)
        defer { window.close() }
        try await settle()
        // The picture is in the display's colour space: which of red and green leads tells the two films apart.
        func leadsGreen() throws -> Bool {
            let seen = try colour(host, x: 100, y: 75)
            return seen.greenComponent > seen.redComponent + 0.25
        }
        func leadsRed() throws -> Bool {
            let seen = try colour(host, x: 100, y: 75)
            return seen.redComponent > seen.greenComponent + 0.25
        }
        #expect(try leadsRed(), "the first film")
        window.setCovered(true)
        try await settle()
        film(600)
        try await settle()
        #expect(try leadsRed(), "a covered window took the new film")
        window.setCovered(false)
        try await settle()
        #expect(try leadsGreen(), "uncovered, the new film")
        window.setCovered(true)
        try await settle()
        let again = try colour(host, x: 100, y: 75)
        #expect(try leadsGreen(), "covered again, the old film is back: \(again)")
    }

    @Test("An open tool window of an empty room is drawn again when the system changes appearance", arguments: [false, true])
    func emptyRoomFollowsTheSystem(hasStage: Bool) async throws {
        _ = NSApplication.shared
        let before = NSApp.appearance
        defer { NSApp.appearance = before }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let stage = hasStage ? RoomStage() : nil
        let (window, host) = window(RoomToolGround(stage: stage), width: 200, height: 150)
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        try await settle()
        let dark = try colour(host, x: 30, y: 130)
        #expect(dark.alphaComponent > 0.9, "the picture is empty")
        NSApp.appearance = NSAppearance(named: .aqua)
        // As the main window does for its stage.
        stage?.isDark = false
        try await settle()
        let light = try colour(host, x: 30, y: 130)
        #expect(light.redComponent + light.greenComponent + light.blueComponent > dark.redComponent + dark.greenComponent + dark.blueComponent + 0.03,
                "dark \(dark), light \(light)")
    }

    // MARK: Smart lists

    static let emptyCases = ["no lists", "no matches", "failed"]

    @Test("The empty states of the smart list window stand off the edge and the divider", arguments: emptyCases, [CGFloat(780), 520])
    func emptyStatesAreInset(state: String, width: CGFloat) async throws {
        let data = switch state {
        case "no lists": SmartPlaylistWindowFixture.empty
        case "no matches": SmartPlaylistWindowFixture.noMatches
        default: SmartPlaylistWindowFixture.failed
        }
        let (window, host) = window(RoomToolWindow(stage: nil) { SmartPlaylistWindowView(data: data) }, width: width, height: 560)
        defer { window.close() }
        try await settle()
        let rep = try bitmap(host)
        let scale = CGFloat(rep.pixelsWide) / width
        // The content column starts at the window's edge when narrow, else at the divider after the sidebar.
        let column = SmartPlaylistWindowRules.isNarrow(width: width) ? 0 : FlayerMetrics.smartPlaylistSidebarWidth + FlayerMetrics.hairlineWidth
        func ink(_ from: CGFloat, _ to: CGFloat) -> Int {
            var count = 0
            // Below the headers, above the foot of the window.
            for y in stride(from: Int(190 * scale), to: Int(510 * scale), by: 1) {
                for x in Int(from * scale)..<Int(to * scale) where (rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.6 { count += 1 }
            }
            return count
        }
        #expect(ink(column + RoomMetrics.toolInset, width) > 40, "nothing is drawn")
        #expect(ink(column + 1, column + RoomMetrics.toolInset - 2) == 0, "\(state) at \(width): words at the edge of the column")
    }

    // MARK: The buttons of subtitle timing

    struct SyncCase: CustomTestStringConvertible, Sendable {
        let language: FlayerL10n.Language
        let width, scale: CGFloat
        var testDescription: String { "\(language) \(Int(width)) x\(scale)" }
    }

    @Test("The two result buttons of subtitle timing never make the page wider than the window", arguments: [
        SyncCase(language: .fr, width: 480, scale: 1), SyncCase(language: .fr, width: 560, scale: 1.5), SyncCase(language: .ru, width: 560, scale: 1.5),
        SyncCase(language: .de, width: 560, scale: 1.5), SyncCase(language: .es, width: 560, scale: 1.5),
    ])
    func syncResultFits(_ item: SyncCase) {
        _ = NSApplication.shared
        FlayerL10n.$override.withValue(item.language) {
            let view = LocalSubtitleSyncView(data: LocalSubtitleSyncFixture.data(phase: .result(LocalSubtitleSyncFixture.summary)))
                .environment(\.flayerTextScale, item.scale)
            let taken = LibraryToolsHostedWidthProbe.reportedWidth(of: view, offered: item.width)
            #expect(taken <= item.width + 0.5, "the page takes \(taken) of \(item.width)")
        }
    }

    /// The height of the run bar of a tool as it lays itself out in a window of `width`.
    private func barHeight(_ bar: LocalToolRunBar, width: CGFloat, scale: CGFloat) -> CGFloat {
        NSHostingView(rootView: bar.flayerFamilyRoot(.room).environment(\.flayerTextScale, scale).frame(width: width)).fittingSize.height
    }

    @Test("The two result buttons stand side by side whenever they fit, one above the other when they do not", arguments: [
        SyncCase(language: .zhHans, width: 640, scale: 1.5), SyncCase(language: .fr, width: 480, scale: 1),
    ])
    func syncButtonsShareALine(_ item: SyncCase) {
        _ = NSApplication.shared
        FlayerL10n.$override.withValue(item.language) {
            let load = LocalToolRunBar.Action(title: FL("另存并载入"), action: {})
            let save = LocalToolRunBar.Action(title: FL("另存为新字幕…"), action: {})
            let status = FL("正在载入…")
            let one = barHeight(LocalToolRunBar(status: status, isBusy: false, primary: load), width: item.width, scale: item.scale)
            let two = barHeight(LocalToolRunBar(status: status, isBusy: false, primary: load, secondary: save), width: item.width, scale: item.scale)
            if item.language == .zhHans {
                #expect(abs(two - one) < 1, "stacked although they fit: \(two) against \(one)")
            } else {
                #expect(two > one + 20, "side by side although they do not fit: \(two) against \(one)")
            }
        }
    }

    // MARK: The system's sheets

    /// Ending a file panel stops the main run loop. In a test process that is the loop the whole run waits in, and the process would
    /// exit with status 0 halfway: the sheet is ended inside a run of the loop of its own, which takes the stop.
    private func end(_ sheet: NSWindow, of parent: NSWindow) {
        RunLoop.main.perform { MainActor.assumeIsolated { parent.endSheet(sheet) } }
        let deadline = Date(timeIntervalSinceNow: 1)
        while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: deadline) }
    }

    @Test("The system's alert and file panel over a tool window follow the system's appearance")
    func systemSheetsFollowTheSystem() async throws {
        _ = NSApplication.shared
        let before = NSApp.appearance
        defer { NSApp.appearance = before }
        NSApp.appearance = NSAppearance(named: .aqua)
        let parent = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 700, height: 500), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.appearance = NSAppearance(named: .darkAqua)
        parent.alphaValue = 0
        parent.orderBack(nil)
        defer { parent.close() }

        let alert = NSAlert()
        alert.messageText = "x"
        alert.window.attachInSystemAppearance { alert.beginSheetModal(for: parent) { _ in } }
        try await settle()
        #expect(parent.attachedSheet === alert.window, "the alert is not attached")
        #expect(!Self.isDark(alert.window.effectiveAppearance), "the alert is dark under a light system")
        end(alert.window, of: parent)

        let panel = NSSavePanel()
        panel.attachInSystemAppearance { panel.beginSheetModal(for: parent) { _ in } }
        try await settle()
        #expect(parent.attachedSheet === panel, "the panel is not attached")
        #expect(!Self.isDark(panel.effectiveAppearance), "the panel is dark under a light system")
        end(panel, of: parent)
        #expect(parent.attachedSheet == nil)
    }

    // MARK: Close and start

    struct RunCase: CustomTestStringConvertible, Sendable {
        let language: FlayerL10n.Language
        let width, scale: CGFloat
        let caption: Bool
        var testDescription: String { "\(language) \(Int(width)) x\(scale) caption \(caption)" }
    }

    private struct Bar: View {
        let caption: String?
        let recorder: TranscriptionRunBarGeometryRecorder
        @FocusState private var focused: TranscriptionRunBarButton.Kind?

        var body: some View {
            TranscriptionRunBar(
                run: nil, showsSteps: false, remoteSource: false, isRunning: false, progress: nil, reportsInCard: false, message: nil,
                runSummary: nil, pageStatus: nil, installationProblem: nil, caption: caption,
                buttons: TranscriptionRunBarModel.buttons(isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false,
                                                          run: nil, noModel: false, startBlock: nil, translates: false, engineProblem: nil,
                                                          retryLanguageProblem: nil),
                focusedButton: $focused, onAction: { _ in }, close: {})
                .environment(\.transcriptionRunBarGeometry, recorder)
        }
    }

    @Test("Close stands with Start under a long caption too, and neither title is cut", arguments: [
        RunCase(language: .de, width: 560, scale: 1, caption: true), RunCase(language: .zhHans, width: 560, scale: 1, caption: false),
        RunCase(language: .de, width: 480, scale: 1.5, caption: false), RunCase(language: .fr, width: 480, scale: 1.5, caption: false),
        RunCase(language: .ru, width: 480, scale: 1.5, caption: false), RunCase(language: .ru, width: 480, scale: 1.5, caption: true),
    ])
    func closeAndStart(_ item: RunCase) async throws {
        try await FlayerL10n.$override.withValue(item.language) {
            let recorder = TranscriptionRunBarGeometryRecorder()
            let caption = item.caption ? FL("可以现在开始；字幕会在视频载入后自动加载。") : nil
            let (window, _) = window(Bar(caption: caption, recorder: recorder).environment(\.flayerTextScale, item.scale)
                .frame(maxHeight: .infinity, alignment: .top), width: item.width, height: 320)
            defer { window.close() }
            try await settle()
            let close = try #require(recorder.buttonFrames[TranscriptionRunBarModel.closeIdentifier], "no Close button")
            let start = try #require(recorder.buttonFrames[TranscriptionRunBarModel.primaryIdentifier])
            let title = try #require(TranscriptionRunBarModel.buttons(
                isRunning: false, isCancelling: false, showsStartButton: true, canRetryTranslation: false, run: nil, noModel: false,
                startBlock: nil, translates: false, engineProblem: nil, retryLanguageProblem: nil).first?.title)
            let whole = NSHostingView(rootView: FlayerPillButton(title: title, style: .prominent) {}
                .environment(\.flayerTextScale, item.scale).fixedSize()).fittingSize.width
            #expect(start.width >= whole - 0.5, "the Start title is cut: \(start.width) of \(whole)")
            let wholeClose = NSHostingView(rootView: FlayerPillButton(title: FL("关闭", context: "close"), style: .secondary) {}
                .environment(\.flayerTextScale, item.scale).fixedSize()).fittingSize.width
            #expect(close.width >= wholeClose - 0.5, "the Close title is cut: \(close.width) of \(wholeClose)")
            for frame in [close, start] { #expect(frame.minX >= 0 && frame.maxX <= item.width + 0.5, "\(frame) leaves the window") }
            #expect(!close.intersects(start))
        }
    }

    // MARK: What the window is sized by

    @Test("The height a tool window is sized by holds the whole page of a finished analysis")
    func episodeResultsFit() throws {
        let data = EpisodePatternsFixture.data(phase: .result(EpisodePatternsFixture.openingEnding))
        let needed = try #require(FlayerUtilityWindows.fittingHeight(of: RoomToolWindow(stage: nil) { EpisodePatternsView(data: data) },
                                                                    width: FlayerMetrics.utilityEpisodePatternsSize.width))
        // The page at the designed height is cut: the window has to know that it needs more.
        #expect(needed > 900, "\(needed)")
        let (window, host) = window(RoomToolWindow(stage: nil) { EpisodePatternsView(data: data) },
                                    width: FlayerMetrics.utilityEpisodePatternsSize.width, height: needed)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scrollers = Self.scrollViews(in: host)
        #expect(!scrollers.isEmpty, "no scroll view to measure")
        for scroller in scrollers {
            #expect((scroller.documentView?.frame.height ?? 0) <= scroller.contentView.bounds.height + 1, "the page still scrolls at \(needed)")
        }
    }

    @Test("What goes under the run bar of a tool window dissolves before it gets there")
    func pageFadesAboveTheRunBar() async throws {
        let data = EpisodePatternsFixture.data(phase: .result(EpisodePatternsFixture.openingEnding))
        let width = FlayerMetrics.utilityEpisodePatternsSize.width
        let needed = try #require(FlayerUtilityWindows.fittingHeight(of: RoomToolWindow(stage: nil) { EpisodePatternsView(data: data) }, width: width))
        // Lower than the page by these amounts, the foot of the scrolling area runs through the explanation at the end of the page.
        // Several amounts, so that at one of them a line of text lies right at the foot.
        var above: CGFloat = 0, last: CGFloat = 0
        for short in stride(from: CGFloat(40), through: 68, by: 4) {
            let (window, host) = window(RoomToolWindow(stage: nil) { EpisodePatternsView(data: data) }, width: width, height: needed - short)
            defer { window.close() }
            try await settle()
            let scroller = try #require(Self.scrollViews(in: host).first, "no scroll view to measure")
            let foot = scroller.convert(scroller.bounds, to: host).maxY
            let rep = try bitmap(host)
            let scale = CGFloat(rep.pixelsWide) / width
            func brightest(from top: CGFloat, to bottom: CGFloat) -> CGFloat {
                var most: CGFloat = 0
                for y in Int(top * scale)..<Int(bottom * scale) {
                    for x in Int(RoomMetrics.toolInset * scale)..<Int((width - RoomMetrics.toolInset) * scale) {
                        most = max(most, rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0)
                    }
                }
                return most
            }
            above = max(above, brightest(from: foot - 60, to: foot - 30))
            last = max(last, brightest(from: foot - 6, to: foot))
        }
        #expect(above > 0.6, "no words above the foot: \(above)")
        #expect(last < above * 0.6, "words are cut at full strength at the foot: \(last) against \(above)")
    }

    @Test("A tool window grows to its whole page when the screen holds it")
    func growsToTheWholePage() {
        #expect(FlayerUtilityWindows.grownHeight(current: 640, needed: 950, visibleHeight: 1000) == 950)
        #expect(FlayerUtilityWindows.grownHeight(current: 640, needed: 1100, visibleHeight: 1000) == 920)
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
    }

    @MainActor private final class Probes {
        var frames: [String: CGRect] = [:]
    }

    @Test("Scrolled to its end the result list shows the load-more row whole")
    func loadMoreAtTheEnd() async throws {
        let probes = Probes()
        let view = RoomToolWindow(stage: nil) { SmartPlaylistWindowView(data: SmartPlaylistWindowFixture.results) }
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerLayoutProbe) { id, rect in probes.frames[id] = rect }
        let (window, host) = window(view, width: 780, height: 560)
        defer { window.close() }
        try await settle()
        let table = try #require(Self.tables(in: host).first { $0.numberOfRows == SmartPlaylistWindowFixture.matches.count + 1 })
        table.scrollRowToVisible(table.numberOfRows - 1)
        let clip = try #require(table.enclosingScrollView?.contentView)
        clip.scroll(to: NSPoint(x: 0, y: table.frame.height - clip.bounds.height + (table.enclosingScrollView?.contentInsets.bottom ?? 0)))
        try await settle()
        #expect(table.visibleRect.contains(table.rect(ofRow: table.numberOfRows - 1).insetBy(dx: 1, dy: 1)))
        // From the status line upwards: the first thing drawn under the middle of the result column is the button's lower edge.
        let probed = try #require(probes.frames["smartPlaylist.status"], "no status line")
        // The probe measures below the title bar's safe area and the picture from the top of the window. The status line ends the window.
        let status = probed.offsetBy(dx: 0, dy: host.bounds.height - probed.maxY)
        let rep = try bitmap(host)
        let scale = CGFloat(rep.pixelsWide) / 780
        let column = FlayerMetrics.smartPlaylistSidebarWidth + FlayerMetrics.hairlineWidth
        func red(_ x: CGFloat, _ y: CGFloat) -> CGFloat { rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)?.redComponent ?? 0 }
        let middle = (column + 780) / 2
        let edge = stride(from: status.minY - 3, to: status.minY - 120, by: -0.5).first { y in
            stride(from: middle - 30, through: middle + 30, by: 1).contains { abs(red($0, y) - red(middle - 70, y)) > 0.025 }
        }
        let bottom = try #require(edge, "no button above the status line")
        // The list adds some room of its own under the row: the step above `xl` is what tells the row's own room from that.
        #expect(status.minY - bottom >= FlayerSpace.xl + FlayerSpace.sm, "the button stands \(status.minY - bottom) above the status line")
        if let folder = ProcessInfo.processInfo.environment["FLAYER_TEST_PICTURES"] {
            let png = try #require(try bitmap(host).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("smart-list-scrolled-to-end.png"))
        }
    }

    // MARK: The list's own highlight

    private static func tables(in view: NSView) -> [NSTableView] {
        ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap { tables(in: $0) }
    }

    @Test("The result list keeps the system highlight off after changing lists and loading again")
    func plainSelectionStays() async throws {
        func page(_ data: SmartPlaylistWindowData) -> AnyView {
            AnyView(RoomToolWindow(stage: nil) { SmartPlaylistWindowView(data: data) }.frame(width: 780, height: 420))
        }
        let (window, host) = window(page(SmartPlaylistWindowFixture.results), width: 780, height: 420)
        defer { window.close() }
        func expectPlain(_ when: String) async throws {
            try await settle()
            let tables = Self.tables(in: host)
            #expect(!tables.isEmpty, "no table \(when)")
            for table in tables {
                #expect(table.selectionHighlightStyle == .none, "\(when)")
            }
        }
        try await expectPlain("at first")
        for table in Self.tables(in: host) { table.scrollRowToVisible(table.numberOfRows - 1) }
        try await expectPlain("after scrolling")
        var other = SmartPlaylistWindowFixture.results
        other.selected = other.summaries.last?.id
        host.rootView = page(other)
        try await expectPlain("after another list")
        host.rootView = page(SmartPlaylistWindowFixture.loading)
        try await settle()
        host.rootView = page(SmartPlaylistWindowFixture.results)
        try await expectPlain("after loading again")
    }
}
