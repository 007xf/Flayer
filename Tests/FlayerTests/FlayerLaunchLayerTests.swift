import AppKit
import Combine
import SwiftUI
import Testing
@testable import Flayer

/// The launch moment on the real home page, with the clock in the test's hand: what is drawn, what it lands on, and what does not wait for it.
@Suite("Flayer launch layer", .serialized)
@MainActor struct FlayerLaunchLayerTests {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    @MainActor private final class Frames: NSObject {
        private(set) var count = 0
        @objc func tick(_ link: CADisplayLink) { count += 1 }
    }

    /// Red, green and blue of a part of the window, one pixel per point.
    private struct Picture: Equatable {
        var pixels: [UInt8]
        /// In pixels.
        var width = 1
        /// What the flame covers, in points from the corner of the part.
        func flameBounds(scale: CGFloat = 2) -> CGRect {
            var box = CGRect.null
            for at in stride(from: 0, to: pixels.count, by: 3) where Int(pixels[at]) > 180 && Int(pixels[at]) - Int(pixels[at + 2]) > 90 {
                box = box.union(CGRect(x: CGFloat(at / 3 % width) / scale, y: CGFloat(at / 3 / width) / scale, width: 1 / scale, height: 1 / scale))
            }
            return box
        }
        var light: Int { pixels.reduce(0) { $0 + Int($1) } }
        var brightest: Int { Int(pixels.max() ?? 0) }
        /// Pixels of the flame: red far above blue.
        var flame: Int { stride(from: 0, to: pixels.count, by: 3).filter { Int(pixels[$0]) > 180 && Int(pixels[$0]) - Int(pixels[$0 + 2]) > 90 }.count }
        var white: Int { stride(from: 0, to: pixels.count, by: 3).filter { pixels[$0] > 235 && pixels[$0 + 1] > 235 && pixels[$0 + 2] > 235 }.count }
    }

    @MainActor private final class Stage {
        let window: NSWindow
        let host: NSHostingView<AnyView>
        let run: FlayerLaunchRun
        private(set) var frames: [String: CGRect] = [:]
        /// How often the home page was evaluated.
        private(set) var evaluations = 0

        init(_ session: FlayerSession, run: FlayerLaunchRun, size: CGSize, textScale: CGFloat, onScreen: Bool) async {
            _ = NSApplication.shared
            self.run = run
            host = NSHostingView(rootView: AnyView(EmptyView()))
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = CGRect(origin: .zero, size: size)
            window = KeyableWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            if onScreen, let screen = NSScreen.main {
                // A few points of it in the lower left corner: the system gives no frames to a window beside the screen.
                window.ignoresMouseEvents = true
                window.level = .statusBar
                window.setFrameOrigin(NSPoint(x: screen.frame.minX - size.width + 4, y: screen.frame.minY - size.height + 4))
                window.orderFrontRegardless()
            } else {
                window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                window.orderBack(nil)
            }
            session.ui.pagesObserver = { [weak self] name in if name == "home" { self?.evaluations += 1 } }
            host.rootView = AnyView(GeometryReader { proxy in
                HomeView(session: session, launch: run)
                    .environment(\.roomFrame, RoomLayout.frame(windowSize: proxy.size, sidebarWidth: HomeSidebar.width(textScale: textScale),
                                                               sidebarHidden: session.ui.navigation.sidebarHidden))
            }
            .environment(\.roomStage, session.ui.stage)
            .environment(\.flayerLayoutProbe) { [weak self] in self?.frames[$0] = $1 }
            .coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerTextScale, textScale)
            .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true))
            .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
            .background(Color.black)
            .flayerFamilyRoot(.room)
            .flayerHostedRoot())
            await settle()
        }

        func close() { window.contentView = nil; window.close() }

        func settle(_ passes: Int = 8) async {
            for _ in 0..<passes {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            host.layoutSubtreeIfNeeded()
        }

        func until(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<400 {
                if condition() { try? await Task.sleep(for: .milliseconds(250)); await settle(); return true }
                try? await Task.sleep(for: .milliseconds(10))
                await settle(1)
            }
            return false
        }

        /// Lets the moment run up to an instant.
        func advance(to seconds: Double) async {
            run.step(seconds - run.seconds)
            await settle()
        }

        func press(_ id: String) async throws {
            let frame = try #require(frames[id], "no \(id)")
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: frame.midX, y: host.bounds.height - frame.midY), modifierFlags: [],
                                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                                 eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
            await settle()
        }

        /// `scale` pixels for a point.
        func picture(_ part: CGRect? = nil, scale: Int = 2) throws -> Picture { try Self.picture(host, part, scale: scale) }

        static func picture(_ host: NSView, _ part: CGRect? = nil, scale: Int = 2) throws -> Picture {
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * scale, pixelsHigh: Int(host.bounds.height) * scale,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.bitmapData), step = rep.bitsPerPixel / 8, part = (part ?? host.bounds).intersection(host.bounds)
            var pixels: [UInt8] = []
            for y in Int(part.minY) * scale..<Int(part.maxY.rounded(.up)) * scale {
                for x in Int(part.minX) * scale..<Int(part.maxX.rounded(.up)) * scale {
                    let at = y * rep.bytesPerRow + x * step
                    pixels += [data[at], data[at + 1], data[at + 2]]
                }
            }
            return Picture(pixels: pixels, width: (Int(part.maxX.rounded(.up)) - Int(part.minX)) * scale)
        }

        /// The middle of the window, where the mark is drawn.
        var middle: CGRect {
            let size = FlayerBrandLockup.size(scale: FlayerLaunchMoment.startScale)
            return CGRect(x: ((host.bounds.width - size.width) / 2).rounded(), y: ((host.bounds.height - size.height) / 2).rounded(), width: size.width.rounded(), height: size.height.rounded())
        }
    }

    private static let size = CGSize(width: 1180, height: 760)

    private func withLaunch(size: CGSize = Self.size, textScale: CGFloat = 1, plays: Bool = true, sidebarHidden: Bool = false, run: FlayerLaunchRun? = nil, onScreen: Bool = false,
                            _ body: (FlayerSession, Stage) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "launch"); defer { rig.finish() }
        try rig.insert("Night Shift S02E05.mkv", daysAgo: 1, position: 1500)
        try rig.insert("Harbor Lights (2021).mkv", daysAgo: 2, position: 900)
        try rig.insert("Copper Hills (2014).mkv", daysAgo: 3, watched: true)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: rig.library, commandDefaults: defaults))
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        session.attachedPreferences = prefs
        session.ui.navigation.setSidebarHidden(sidebarHidden)
        await session.home.model.refreshAndWait()
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            let stage = await Stage(session, run: run ?? FlayerLaunchRun(plays: plays, drivesItself: false), size: size, textScale: textScale, onScreen: onScreen)
            defer { stage.close() }
            #expect(await stage.until { stage.frames["home.hero.play"] != nil })
            try await body(session, stage)
        }
        await session.controller.shutdown()
    }

    // MARK: What it costs

    /// Evaluating the page means all of it: tens of milliseconds. The start and the end may each cost one evaluation, a frame none.
    @Test func theMomentDoesNotEvaluateThePageForItsFrames() async throws {
        try await withLaunch { _, stage in
            let before = stage.evaluations
            #expect(before > 0)
            for _ in 0..<80 { stage.run.step(1.0 / 60); await stage.settle(1) }
            #expect(stage.run.phase == .done)
            #expect(stage.evaluations - before <= 2, "\(stage.evaluations - before)")
        }
    }

    // MARK: Where it lands

    /// The last frame of the moment and the page at rest are the same picture, all over the window.
    private func expectLanding(_ stage: Stage, _ place: CGRect, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await stage.advance(to: 1.29)
        #expect(stage.run.phase == .running && stage.run.look(frozen: nil).showsLayer, sourceLocation: sourceLocation)
        let flying = try stage.picture(place), whole = try stage.picture()
        stage.run.step(0.02)
        await stage.settle()
        #expect(stage.run.phase == .done, sourceLocation: sourceLocation)
        let landed = try stage.picture(place)
        #expect(flying.flame > 100, "the mark is in the picture: \(flying.flame)", sourceLocation: sourceLocation)
        #expect(flying == landed, "the mark", sourceLocation: sourceLocation)
        try #expect(try whole == stage.picture(), "the window", sourceLocation: sourceLocation)
    }

    @Test(arguments: [1.0, FlayerTextSize.largest.scale]) func theMarkLandsOnTheSidebarsOwn(textScale: CGFloat) async throws {
        try await withLaunch(textScale: textScale) { _, stage in
            let row = try #require(stage.frames["home.side.brand"]), landing = try #require(stage.run.landing)
            #expect(landing.origin == CGPoint(x: row.minX + FlayerSpace.sm, y: row.minY) && landing == FlayerLaunchLayer.Pose.sidebar, "\(landing)")
            try #expect(try stage.picture(row).flame == 0, "not there before it has landed")
            try await expectLanding(stage, row)
            try #expect(try stage.picture(row).white > 100, "the word")
        }
    }

    @Test(arguments: [(CGSize(width: 1180, height: 760), true), (CGSize(width: 700, height: 560), false)])
    func withoutASidebarTheMarkLandsOnTheButton(size: CGSize, hidden: Bool) async throws {
        try await withLaunch(size: size, sidebarHidden: hidden) { session, stage in
            #expect(stage.frames["home.side.brand"] == nil)
            let button = try #require(stage.frames["home.top.selector"]), target = FlayerLaunchLayer.Pose.button
            #expect(button.insetBy(dx: 9, dy: 9) == target, "\(button) \(target)")
            await stage.advance(to: 1.0801)
            try #expect(try stage.picture(target).flame > 100, "it has arrived")
            // The flying mark alone, against the button's own: two cuts of one mark, so the same place and not the same pixels.
            let flying = try alone(at: 1.0801, session: session, size: size, target).flameBounds()
            try #expect(try stage.picture(FlayerLaunchLayer.Pose.sidebar).flame == 0, "and is not where the sidebar would have it")
            try await expectLanding(stage, button)
            let own = try stage.picture(target).flameBounds()
            for (a, b) in [(flying.minX, own.minX), (flying.maxX, own.maxX), (flying.minY, own.minY), (flying.maxY, own.maxY)] {
                #expect(abs(a - b) <= 1, "\(flying) \(own)")
            }
        }
    }

    @Test func theRibbonIsDrawnAndThePageComesUpFromBelowUnderARowThatStays() async throws {
        try await withLaunch { _, stage in
            let play = try #require(stage.frames["home.hero.play"]), field = try #require(stage.frames["home.top.field"])
            var drawn: [Int] = []
            for instant in [0.0, 0.2, 0.3, 0.55] { await stage.advance(to: instant); drawn.append(try stage.picture(stage.middle).flame) }
            #expect(drawn[0] == 0 && drawn[1] > 100 && drawn[2] > drawn[1] && drawn[3] > drawn[2], "\(drawn)")
            let everywhere = try stage.picture().flame
            #expect(everywhere == drawn[3], "nothing else can be seen yet: \(everywhere)")
            await stage.advance(to: 1.31)
            let rest = try #require(stage.frames["home.hero.play"])
            #expect(play.minY - rest.minY == 14 && stage.frames["home.top.field"] == field)
        }
    }

    /// Only the launch layer, over black.
    private func alone(at seconds: Double, session: FlayerSession, size: CGSize, _ part: CGRect) throws -> Picture {
        // A run of its own: it ends with the view.
        let run = FlayerLaunchRun(plays: true, drivesItself: false)
        run.step(seconds)
        let host = NSHostingView(rootView: FlayerLaunchLayer(run: run, session: session, size: size, sidebarVisible: false)
            .background(Color.black).flayerFamilyRoot(.room).flayerHostedRoot())
        host.sizingOptions = []; host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        return try Stage.picture(host, part)
    }

    /// Making one means halving the artwork several times over.
    @Test func noFrameHasAPictureToMake() async throws {
        func made() -> Set<String> {
            let store = FlayerBrandImageStore.shared
            return Set((Mirror(reflecting: store).children.first { $0.label == "renditions" }?.value as? [String: CGImage] ?? [:]).keys)
        }
        FlayerBrandImageStore.shared.reset()
        try await withLaunch(sidebarHidden: true) { _, stage in
            _ = try stage.picture()
            let before = made()
            #expect(before.count >= 2, "\(before)")
            for step in 1...26 { await stage.advance(to: Double(step) * 0.05); _ = try stage.picture() }
            #expect(stage.run.phase == .done && made() == before, "\(made().subtracting(before))")
        }
    }

    @Test func theRibbonBeginsAtTheTipOfTheFlame() async throws {
        try await withLaunch { _, stage in
            await stage.advance(to: 0.12)
            let mark = CGRect(origin: stage.middle.origin, size: CGSize(width: 112, height: 112)), drawn = try stage.picture(mark).flameBounds()
            #expect(!drawn.isNull && drawn.minY < 14 && drawn.maxY < 62 && drawn.maxX < 80, "\(drawn)")
        }
    }

    @Test func theWayIsTheSamples() {
        let size = Self.size, landing = FlayerLaunchLayer.Pose.sidebar
        func pose(_ t: Double, _ landing: CGRect?) -> FlayerLaunchLayer.Pose { .at(FlayerLaunchMoment.frame(at: t), seconds: t, size: size, landing: landing) }
        func middle(_ pose: FlayerLaunchLayer.Pose) -> CGFloat { pose.origin.y + 16 * pose.scale }
        let start = pose(0.3, landing), half = pose(0.85, landing), end = pose(1.1, landing)
        #expect(start.scale == 3.5 && middle(start) == 380 && abs(start.origin.x - (1180 - FlayerBrandLockup.size(scale: 3.5).width) / 2) < 1e-9)
        #expect(abs(half.origin.x - (start.origin.x + landing.minX) / 2) < 1e-9 && abs(middle(half) - (380 + landing.midY) / 2) < 1e-9)
        #expect(end == .init(scale: 1, origin: landing.origin, word: 1, opacity: 1))
        let button = pose(1.0801, nil)
        #expect(button.scale == 26.0 / 32 && button.origin == CGPoint(x: 87, y: 25) && button.word == 0 && button.opacity > 0.99 && pose(1.29, nil).opacity == 0)
    }

    // MARK: What does not wait

    @Test func aControlTakesAClickOnceItCanBeSeenAndNotBefore() async throws {
        try await withLaunch { session, stage in
            for instant in [0.0, 0.5, 0.85] {
                await stage.advance(to: instant)
                try await stage.press("home.hero.detail")
                #expect(session.ui.navigation.route == .home && stage.run.phase == .running, "nothing is there yet at \(instant)")
            }
            await stage.advance(to: 0.88)
            try await stage.press("home.hero.detail")
            #expect(session.ui.navigation.route.titleKey != nil)
            #expect(stage.run.phase == .done, "and the page it opened does not wait either")
        }
    }

    @Test func aShortcutFindsThePageAtRest() async throws {
        try await withLaunch { session, stage in
            await stage.advance(to: 0.3)
            session.ui.overlay = .palette
            await stage.settle()
            #expect(stage.run.phase == .done && stage.run.look(frozen: nil) == .init(frame: .end, showsLayer: false, showsLanded: true))
            try #expect(try stage.picture(stage.frames["home.side.brand"]).flame > 100)
        }
    }

    @Test func aFilmWithoutTheCameraAndWhateverCoversThePageEndTheMoment() async throws {
        let ends: [(FlayerSession) -> Void] = [
            { $0.model.phase = .playing; $0.model.media = FlayerMediaInfo(title: "Sky Tale", engine: .mpv, renderer: "gpu") },
            { $0.ui.roomCover.set(UUID(), covers: true) }]
        for (number, end) in ends.enumerated() {
            try await withLaunch { session, stage in
                await stage.advance(to: 0.3)
                #expect(stage.run.phase == .running)
                end(session)
                await stage.settle()
                #expect(stage.run.phase == .done, "\(number)")
            }
        }
    }

    @Test func aFilmSendsTheMarkAwayAtOnce() async throws {
        try await withLaunch { session, stage in
            let ui = session.ui, view = RoomStageView(stage: ui.stage)
            let camera = RoomCamera(window: stage.window, view: view, ui: ui, around: .init(
                hasMedia: { false }, isSeen: { true }, isFree: { false }, firstFrame: { false }, reducesMotion: { false }, pause: {}, close: {},
                contentX: { _ in 216 }, frozen: { nil }, holdsWindow: { _ in }, changed: {}))
            await stage.advance(to: 0.6)
            try #expect(try stage.picture(stage.middle).flame > 1000)
            let light = stage.run.look(frozen: nil).frame
            camera.enter(RoomCue())
            #expect(ui.roomMove == .entering)
            await stage.settle()
            #expect(stage.run.phase == .yielded && stage.run.look(frozen: nil) == .init(frame: light, showsLayer: false, showsLanded: false))
            try #expect(try stage.picture().flame == 0, "no mark anywhere, and the page does not flash up")
            stage.run.step(1)
            #expect(stage.run.look(frozen: nil).frame == light, "the camera alone goes on")
            // Back without a film (it could not be opened, or Escape): the page comes up again, and not from one frame to the next.
            let play = try #require(stage.frames["home.hero.play"])
            ui.roomMove = .leaving
            await stage.settle(2)
            #expect(stage.run.phase == .done)
            let first = try stage.picture(play).light
            try await Task.sleep(for: .milliseconds(600))
            await stage.settle()
            let whole = try stage.picture(play).light
            #expect(whole > 100_000 && first < whole / 2, "\(first) of \(whole)")
            try #expect(try stage.picture(stage.frames["home.side.brand"]).flame > 100)
        }
    }

    @Test func theLandingFollowsAWindowThatChangesItsSize() async throws {
        try await withLaunch { _, stage in
            await stage.advance(to: 0.55)
            stage.window.setContentSize(CGSize(width: 1000, height: 640))
            await stage.settle()
            let mark = CGRect(x: stage.middle.minX, y: stage.middle.minY, width: 112, height: 112).insetBy(dx: -2, dy: -2)
            let all = try stage.picture().flame, inMiddle = try stage.picture(mark).flame
            #expect(all > 1000 && all == inMiddle, "it stands in the middle of the new size: \(inMiddle) of \(all)")
            #expect(stage.host.bounds.size == CGSize(width: 1000, height: 640) && stage.run.phase == .running)
            let field = try #require(stage.frames["home.hero.play"])
            #expect(field.maxY < 640)
            await stage.advance(to: 1.0801)
            try await expectLanding(stage, try #require(stage.frames["home.side.brand"]))
        }
    }

    @Test func hidingTheSidebarSendsTheMarkToTheButtonAndShowingItBack() async throws {
        try await withLaunch { session, stage in
            await stage.advance(to: 0.7)
            session.ui.navigation.setSidebarHidden(true)
            await stage.settle()
            #expect(stage.run.phase == .running && stage.frames["home.top.selector"] != nil, "it is hidden at once")
            await stage.advance(to: 1.0801)
            try #expect(try stage.picture(FlayerLaunchLayer.Pose.button).flame > 100)
            try #expect(try stage.picture(FlayerLaunchLayer.Pose.sidebar).flame == 0, "and is not where the sidebar would have it")
        }
        try await withLaunch(sidebarHidden: true) { session, stage in
            await stage.advance(to: 0.7)
            session.ui.navigation.setSidebarHidden(false)
            await stage.settle()
            try await expectLanding(stage, try #require(stage.frames["home.side.brand"]))
        }
    }

    @Test func somethingDraggedOverTheWindowSendsTheMarkAway() async throws {
        try await withLaunch { session, stage in
            await stage.advance(to: 0.6)
            let before = try stage.picture().flame
            session.ui.dropTargeted = true
            await stage.settle()
            let after = try stage.picture(stage.middle).flame
            #expect(before > 1000 && stage.run.phase == .done && after == 0, "\(before) \(after)")
            session.ui.dropTargeted = false
        }
    }

    /// The sidebar comes before the page beside it.
    @Test func aRowOfTheSidebarTakesAClickOnceItCanBeSeen() async throws {
        try await withLaunch { session, stage in
            let row = "home.side.page." + HomePage.recents.symbol
            await stage.advance(to: 0.77)
            try await stage.press(row)
            #expect(session.ui.navigation.route == .home && stage.run.phase == .running)
            await stage.advance(to: 0.80)
            try await stage.press(row)
            #expect(session.ui.navigation.route == .recents && stage.run.phase == .done)
        }
    }

    @Test func theSidebarIsAsBrightAsTheTimelineSays() async throws {
        try await withLaunch { _, stage in
            // The lowest row: the mark flies past the upper ones.
            let row = try #require(stage.frames["home.side.settings"])
            var seen: [Int] = []
            for instant in [0.88, 0.98] { await stage.advance(to: instant); seen.append(try stage.picture(row).brightest) }
            await stage.advance(to: 1.31)
            let full = Double(try stage.picture(row).brightest)
            #expect(full > 150 && abs(Double(seen[0]) - full * 0.578125) <= 4 && abs(Double(seen[1]) - full * 0.875) <= 4, "\(seen) of \(full)")
        }
    }

    // MARK: The clock

    /// The one test in which the display's clock runs the moment.
    @Test func theClockOfTheDisplayBringsItToItsEnd() async throws {
        let run = FlayerLaunchRun(plays: true)
        var seen: [Double] = []
        let watch = run.$seconds.sink { seen.append($0) }
        defer { watch.cancel() }
        try await withLaunch(run: run, onScreen: true) { _, stage in
            for _ in 0..<800 where run.phase != .done { try await Task.sleep(for: .milliseconds(10)); await stage.settle(1) }
            #expect(run.phase == .done)
            func runs() { #expect(Set(seen).count > 10 && (seen.last ?? 0) > 1.1 && seen == seen.sorted(), "\(seen.count) values up to \(seen.last ?? -1)") }
            // With the display asleep or the screen locked nobody gets frames. A link of the test's own on the same window tells that from a
            // clock that does not run.
            let frames = Frames(), link = try #require(stage.window.contentView).displayLink(target: frames, selector: #selector(Frames.tick(_:)))
            link.add(to: .main, forMode: .common)
            for _ in 0..<100 where frames.count == 0 { try await Task.sleep(for: .milliseconds(10)); await stage.settle(1) }
            link.invalidate()
            if frames.count > 0 { runs() } else { withKnownIssue("no display to give frames", isIntermittent: true) { runs() } }
        }
    }

    // MARK: The ground

    @Test func theStageRemembersWhatWasAskedForWhileItIsHeld() {
        let stage = RoomStage(), run = FlayerLaunchRun(plays: true, drivesItself: false)
        run.holdGround(of: stage)
        for next in [RoomFocus.clear, .soft, .list] { stage.setFocus(next); #expect(stage.focus == .soft) }
        run.finish()
        #expect(stage.focus == .list)
        let other = FlayerLaunchRun(plays: true, drivesItself: false)
        other.holdGround(of: stage)
        stage.setFocus(.clear); stage.setFocus(.soft)
        other.step(0.6)
        #expect(stage.focus == .soft, "the last word counts, also where it is what is shown already")
    }

    @Test func anotherPageOrNoPageLetsGoOfTheGround() async throws {
        try await withLaunch { session, stage in
            await stage.advance(to: 0.3)
            session.ui.navigation.select(.recents)
            await stage.settle()
            #expect(session.ui.stage.focus == .soft)
            // The page asks for the look a held ground has: only another one shows that it was let go.
            session.ui.stage.setFocus(.list)
            #expect(session.ui.stage.focus == .list)
        }
        try await withLaunch { session, stage in
            #expect(session.ui.stage.focus == .soft)
            stage.host.rootView = AnyView(EmptyView())
            await stage.settle()
            #expect(stage.run.phase == .done && session.ui.stage.focus == .clear)
        }
    }

    @Test func theGroundStaysOutOfFocusUntilItsTurn() async throws {
        try await withLaunch { session, stage in
            #expect(session.ui.stage.focus == .soft && session.ui.stage.ground == nil, "without a stored ground as well")
            await stage.advance(to: 0.49)
            #expect(session.ui.stage.focus == .soft)
            await stage.advance(to: 0.501)
            #expect(session.ui.stage.focus == .clear)
            await stage.advance(to: 1.31)
            #expect(stage.run.phase == .done && session.ui.stage.ground == nil, "the moment has not waited for a picture")
        }
        try await withLaunch { session, stage in
            stage.run.yield()
            #expect(session.ui.stage.focus == .clear, "whoever ends the moment ends the wait")
        }
    }

    // MARK: Without it

    @Test func withoutTheMomentThePageIsAtRestFromTheFirstFrame() async throws {
        let run = FlayerLaunchRun(plays: false)
        #expect(run.look(frozen: nil) == .init(frame: .end, showsLayer: false, showsLanded: true) && run.phase == .done)
        try await withLaunch(plays: false) { session, stage in
            #expect(session.ui.stage.focus == .clear)
            try #expect(try stage.picture(stage.frames["home.side.brand"]).flame > 100)
            let still = try stage.picture()
            stage.run.step(0.5)
            await stage.settle()
            try #expect(try stage.run.phase == .done && still == stage.picture())
        }
    }

    /// The system calls nobody for a window that is covered or minimised.
    @Test func aWindowNobodySeesIsNotLeftWithoutAPage() async throws {
        let asleep = FlayerLaunchRun(plays: true, drivesItself: false)
        asleep.guardAgainstStandstill(after: .milliseconds(30))
        for _ in 0..<200 where asleep.phase == .running { try await Task.sleep(for: .milliseconds(10)) }
        #expect(asleep.phase == .done)
        let awake = FlayerLaunchRun(plays: true, drivesItself: false)
        awake.guardAgainstStandstill(after: .milliseconds(60))
        for _ in 0..<20 { awake.step(0.001); try await Task.sleep(for: .milliseconds(10)) }
        #expect(awake.phase == .running)
        awake.finish()
    }
}
