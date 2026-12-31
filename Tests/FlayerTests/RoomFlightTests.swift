import AppKit
import Combine
import SwiftUI
import Testing
@testable import Flayer

/// A window like the app's, with its canvas and views that stand for the film, the pages and the controls. It is never shown; the clock is
/// in the test's hand.
@MainActor
private final class FlightRig {
    let window = FlayerWindow(contentRect: NSRect(x: 100, y: 100, width: 1180, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
    let ui = FlayerUIState(options: FlayerUIOptions()), canvas = FlayerCanvasView(frame: .zero)
    /// The host of the controls lies over the pages and lets their presses through while they have the pointer.
    private final class Aside: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    let view: RoomStageView, film = NSView(), pages: NSView, player: NSView
    var hasMedia = false, firstFrame = false, isFree = true, reduces = false, isAlone = true, isSeen = true, showsControls = true, holds: [Bool] = [], closes = 0
    var now = 1000.0
    /// How the film's thread is asked to stand still; at once by default.
    var rests: @MainActor (@escaping @MainActor (@escaping () -> Void) -> Void) -> Void = { $0({}) }
    private(set) var camera: RoomCamera!

    var standsAside: (Bool) -> Void = { _ in }, onPause: () -> Void = {}, onHold: (Bool) -> Void = { _ in }

    /// With the hosts the app has, when it is about what a press reaches.
    init(pages hosted: FlayerChromeHostingView? = nil, player controls: FlayerChromeHostingView? = nil) {
        pages = hosted ?? NSView(); player = controls ?? Aside()
        view = RoomStageView(stage: ui.stage)
        window.isReleasedWhenClosed = false
        window.toolbar = NSToolbar(); window.toolbarStyle = .unified
        window.contentView = canvas
        window.isMovableByWindowBackground = true
        for host in [hosted, controls].compactMap({ $0 }) { host.sizingOptions = []; host.safeAreaRegions = [] }
        controls?.isAside = { [unowned self] in FlayerWindowController.pagesTakePointer(hasMedia: hasMedia, move: ui.roomMove, overlay: .none) }
        hosted?.isAside = { [unowned self] in !FlayerWindowController.pagesTakePointer(hasMedia: hasMedia, move: ui.roomMove, overlay: .none) }
        hosted?.isUnlit = { [unowned self] in ui.roomMove == .leaving && ui.roomLights.current.pages <= 0.5 }
        for part in [film, view, pages, player] as [NSView] { part.wantsLayer = true; part.autoresizingMask = []; canvas.addSubview(part) }
        canvas.layers = .init(film: [film, player], stage: view, pages: pages)
        camera = RoomCamera(window: window, view: view, ui: ui, around: .init(
            hasMedia: { [self] in hasMedia }, isSeen: { [self] in isSeen }, isFree: { [self] in isFree }, firstFrame: { [self] in firstFrame }, reducesMotion: { [self] in reduces },
            pause: { [self] in onPause() }, close: { [self] in closes += 1; hasMedia = false }, contentX: { _ in 216 }, frozen: { nil }, holdsWindow: { [self] in holds.append($0); onHold($0) }, standsAside: { [self] in standsAside($0) },
            changed: { [self] in canvas.filmSize = camera?.filmSizeOnTheWay; canvas.pagesSize = ui.roomMove == nil ? nil : ui.roomFrozenSize },
            hosts: { [self] in RoomHosts(pages: pages, player: player, playerIsAlone: isAlone, showsButtons: showsControls && !ui.controlsHeld) }, whileFilmRests: { [self] in rests($0) }))
        camera.clock = { [self] in now }
    }

    var way: RoomTrajectory? { camera.flight.trajectory }
    /// The clock goes on and the camera looks at it, as at a beat.
    func pass(_ seconds: Double) { now += seconds; camera.mediaChanged(aspect: aspect, keepsWindow: hasMedia ? keeps : nil) }
    var aspect: Double?, keeps = false
    func run(_ seconds: Double) { for _ in 0..<Int((seconds * 60).rounded()) { now += 1.0 / 60; camera.step(1.0 / 60) } }

    func play(_ shape: Double = 16.0 / 9) {
        camera.enter(RoomCue(aspect: shape))
        opened(shape)
        run(2)
    }
    func opened(_ shape: Double) { hasMedia = true; firstFrame = true; aspect = shape; camera.mediaChanged(aspect: shape, keepsWindow: false) }

    /// What is left of a way in the window; empty when it is an ordinary one.
    var traces: [String] {
        var all: [String] = []
        if camera.flight.isShaped || camera.flight.trajectory != nil { all.append("flight") }
        if !window.isOpaque { all.append("transparent") }
        if window.backgroundColor == .clear { all.append("no background") }
        if !window.hasShadow { all.append("no shadow") }
        if !window.isMovableByWindowBackground { all.append("not dragged by its ground") }
        if let layer = canvas.layer, layer.masksToBounds || layer.cornerRadius != 0 { all.append("cut") }
        if view.behind.superlayer != nil { all.append("second ground") }
        if view.isFlying { all.append("ground flies") }
        func look(_ layer: CALayer) {
            if FlightKeys.isFlying(layer) { all.append("animation") }
            if let mask = layer.mask { look(mask) }
            layer.sublayers?.forEach(look)
        }
        if let top = canvas.superview?.layer { look(top) }
        if canvas.frame.size != window.frame.size || film.frame.size != window.frame.size { all.append("views \(film.frame) in \(window.frame)") }
        return all
    }
}

@Suite("The way played by the window server", .serialized)
@MainActor struct RoomFlightTests {
    private static let slack = 0.5

    // MARK: The formula

    /// What the spring did before, in eight parts of a frame. The upper and the lower edge of a 16:9 film's window go 48 points each.
    @Test func theFormulaGoesTheWayTheStepsWent() {
        for (from, to, k) in [(0.0, 1.0, RoomSpring.enter), (1.0, 0.0, RoomSpring.leave)] {
            var value = from, speed = 0.0, spring = RoomSpring(from), most = 0.0
            spring.target = to
            for _ in 0..<120 {
                for _ in 0..<8 { speed += (k * k * (to - value) - 2 * k * speed) / 480; value += speed / 480 }
                spring.step(1.0 / 60, stiffness: k)
                most = max(most, abs(spring.value - value) * 48)
            }
            #expect(most < Self.slack, "\(most) points")
        }
    }

    @Test func howOftenTheWayIsLookedAtDoesNotMatter() {
        var often = RoomWay(), once = RoomWay()
        often.spring.target = 1; once.spring.target = 1
        often.filmHeight = RoomSpring(760, tolerance: 0.4); often.filmHeight.target = 494; once.filmHeight = often.filmHeight
        often.lead = .init(left: 0.05, targets: nil); once.lead = often.lead
        for _ in 0..<40 { often.advance(0.01, move: .entering) }
        once.advance(0.4, move: .entering)
        #expect(abs(often.spring.value - once.spring.value) < 1e-9 && abs(often.filmHeight.value - once.filmHeight.value) < 1e-6)
    }

    // MARK: Drawn up at once

    @Test func theWholeWayIsHandedOverInTheTurnOfTheClick() throws {
        let rig = FlightRig(), start = rig.window.frame
        rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180), aspect: 2.39))
        let way = try #require(rig.way), outlines = way.moments.compactMap(\.outline)
        #expect(outlines.count == way.moments.count && outlines[0] == start)
        #expect(way.begins == rig.now && way.ends - rig.now > 1 && way.ends - rig.now < 2)
        #expect(outlines.prefix(6).allSatisfy { $0 == start }, "a twentieth of a second to get ready in")
        #expect(abs(outlines.last!.height - 494) < 0.01 && outlines.last! == CGRect(x: 100, y: 233, width: 1180, height: 494))
        // The window is as large as the way and shows only the outline.
        #expect(rig.window.frame == start && !rig.window.isOpaque && rig.window.backgroundColor == .clear && rig.window.hasShadow)
        #expect(rig.canvas.layer?.cornerRadius == RoomFlight.cornerRadius && rig.canvas.layer?.cornerCurve == .continuous && rig.canvas.layer?.masksToBounds == true)
        let cut = try #require(rig.canvas.layer?.animation(forKey: "way.bounds") as? CAKeyframeAnimation)
        #expect(cut.values?.count == way.moments.count && cut.fillMode == .both && !cut.isRemovedOnCompletion)
        let last = try #require((cut.values?.last as? NSValue)?.rectValue)
        #expect(last == CGRect(x: 0, y: 266, width: 1180, height: 494), "the upper part of the canvas")
        #expect(rig.pages.layer?.animation(forKey: "way.opacity") != nil && RoomFlight.buttons(of: rig.window)?.layer?.animation(forKey: "way.opacity") != nil)
        #expect(rig.film.frame == CGRect(x: 0, y: 266, width: 1180, height: 494), "the film has its size from the start")
    }

    /// The main thread does nothing for a tenth of a second: what the window server has been given stays the same, and the camera is where
    /// the picture is as soon as it looks again.
    @Test func aBusyMainThreadChangesNothingOnTheScreen() throws {
        let rig = FlightRig()
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        let layer = try #require(rig.canvas.layer), way = try #require(rig.way)
        let before = try #require(layer.animation(forKey: "way.position") as? CAKeyframeAnimation)
        #expect(abs(before.beginTime - layer.convertTime(way.begins, from: nil)) < 1e-6)
        usleep(100_000)
        rig.now += 0.3
        rig.hasMedia = true
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false)
        let after = try #require(layer.animation(forKey: "way.position") as? CAKeyframeAnimation)
        #expect(after.beginTime == before.beginTime && after.duration == before.duration && (after.values as? [NSValue]) == (before.values as? [NSValue]))
        let shown = try #require(rig.camera.shownFrame), drawn = try #require(way.moment(at: rig.now).outline)
        #expect(abs(shown.minY - drawn.minY) < Self.slack && abs(shown.height - drawn.height) < Self.slack && drawn.height < 750)
    }

    /// The ground's layers on the way are where they stand when the same moment is simply shown.
    @Test func theLayersFlyWhereTheyWouldStand() throws {
        let rig = FlightRig()
        rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180), aspect: 16.0 / 9))
        let way = try #require(rig.way)
        let still = RoomStageView(stage: rig.ui.stage)
        still.frame = rig.view.frame
        for n in [0, 20, 45, 70, way.moments.count - 1] {
            let moment = way.moments[n]
            still.pose(moment.pose, frozen: moment.frozen, whole: moment.whole)
            let flown = rig.view.flown(n)
            #expect(abs(flown.ground.minX - still.frames.ground.minX) < 0.01 && abs(flown.ground.minY - still.frames.ground.minY) < 0.01 && abs(flown.ground.width - still.frames.ground.width) < 0.01, "\(n)")
            #expect(abs(flown.still.minX - still.frames.still.minX) < 0.01 && abs(flown.still.minY - still.frames.still.minY) < 0.01 && abs(flown.still.height - still.frames.still.height) < 0.01, "\(n)")
            #expect(abs(flown.veil - still.frames.veil) < 0.001)
        }
    }

    /// On the way back the outline grows beyond the film; the ground is there at once, also where the film never was.
    @Test(arguments: [true, false]) func noBlackShowsBesideTheFilmOnTheWayBack(hasStill: Bool) throws {
        let rig = FlightRig()
        rig.play(2.39)
        #expect(rig.camera.leave(still: hasStill ? RoomStageTests.bitmap(320, 180) : nil))
        let way = try #require(rig.way), height = rig.window.frame.height
        #expect(way.moments.allSatisfy { ($0.pose?.veil ?? 0) <= 0.3001 }, "the ground is no darker than under any film that has a still")
        // A film that has not come yet is covered by black, as ever, when there is no still.
        if !hasStill {
            let other = FlightRig()
            other.camera.enter(RoomCue(aspect: 2.39))
            #expect(try #require(other.way).moments.contains { ($0.pose?.veil ?? 0) > 0.99 })
        }
        #expect(rig.view.behind.superlayer === rig.canvas.layer && rig.view.behind.zPosition < 0)
        #expect(way.moments.contains { $0.whole < 1 && ($0.outline?.height ?? 0) > 500 }, "it fades in while the window grows")
        for (n, moment) in way.moments.enumerated() {
            let shown = CGRect(x: 0, y: height - (moment.outline?.height ?? 0), width: 1180, height: moment.outline?.height ?? 0)
            #expect(rig.view.flown(n).behind.insetBy(dx: -0.01, dy: -0.01).contains(shown), "\(n)")
        }
    }

    // MARK: Changed on the way

    private func checkSeam(_ old: RoomTrajectory, _ new: RoomTrajectory, _ what: String) {
        func edges(_ moment: RoomMoment) -> [CGFloat] { [moment.outline?.minY ?? 0, moment.outline?.maxY ?? 0, moment.pose?.ground.width ?? 0] }
        /// Between two of its places the old way goes evenly, as the window server has it.
        func before(_ time: Double) -> [CGFloat] {
            let place = (time - old.begins) / RoomWay.slice, n = min(Int(place), old.moments.count - 2), part = CGFloat(place - Double(n))
            return zip(edges(old.moments[n]), edges(old.moments[n + 1])).map { $0 + ($1 - $0) * part }
        }
        // For two refreshes it goes on as it was.
        for n in 0...4 {
            let time = new.begins + Double(n) * RoomWay.slice
            for (a, b) in zip(edges(new.moments[n]), before(time)) { #expect(abs(a - b) < Self.slack, "\(what), \(n): \(a) \(b)") }
        }
        // And nowhere does the speed jump: a hundred-and-twentieth later it is nearly the same.
        // (The ground of a film higher than the room changes over from the still's scale to the window's: that has always been a bend.)
        for index in 0..<2 {
            let track = new.moments.map { edges($0)[index] }
            for n in 1..<(track.count - 1) { #expect(abs(track[n + 1] - 2 * track[n] + track[n - 1]) < 2.5, "\(what), edge \(index) at \(n)") }
        }
        let widths = new.moments.map { edges($0)[2] }
        for (a, b) in zip(widths, widths.dropFirst()) { #expect(abs(a - b) < 20, "\(what): the ground jumps") }
    }

    @Test func turnedRoundAndReshapedTheWayGoesOnFromWhereItIs() throws {
        let rig = FlightRig()
        rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.opened(16.0 / 9)
        rig.pass(0.25)
        var old = try #require(rig.way)
        #expect(rig.camera.leave(still: nil))
        checkSeam(old, try #require(rig.way), "back")
        rig.pass(0.18)
        old = try #require(rig.way)
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        checkSeam(old, try #require(rig.way), "in again")
        rig.pass(0.1)
        old = try #require(rig.way)
        rig.opened(2.39)
        checkSeam(old, try #require(rig.way), "a wider film")
        rig.pass(0.05)
        old = try #require(rig.way)
        rig.opened(1.2)
        checkSeam(old, try #require(rig.way), "a higher film")
        let highest = try #require(rig.way?.moments.compactMap(\.outline?.height).max())
        #expect(rig.window.frame.height >= highest.rounded(.down), "the window has room for all of it")
        rig.run(2)
        #expect(rig.traces.isEmpty, "\(rig.traces)")
    }

    // MARK: Whose the window is

    /// The table at the head of `RoomCamera`, row by row: what becomes of the window, who has it, and that nothing of a way is left in it.
    @Test func everyRowOfTheTableHolds() {
        let room = CGSize(width: 1180, height: 760)
        func film(_ height: CGFloat) -> CGSize { CGSize(width: 1180, height: height) }
        @MainActor func check(_ row: String, _ size: CGSize, held: Bool, _ rig: FlightRig) {
            #expect(rig.window.frame.size == size && rig.camera.holdsWindow == held, "\(row): \(rig.window.frame), held \(rig.camera.holdsWindow)")
            #expect(rig.traces.isEmpty, "\(row): \(rig.traces)")
        }
        let seen = FlightRig(), start = seen.window.frame
        seen.play(2.39); check("a film starts", film(494), held: true, seen)
        seen.aspect = nil; seen.camera.mediaChanged(aspect: nil, keepsWindow: nil, file: URL(fileURLWithPath: "/next.mkv")); seen.run(1)
        check("the next has not said its shape", film(494), held: true, seen)
        seen.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false); seen.run(2)
        check("the next has another shape", film(664), held: true, seen)
        seen.window.setFrame(NSRect(x: 90, y: 90, width: 1360, height: 765), display: false); seen.run(0.2)
        check("the user resizes it", CGSize(width: 1360, height: 765), held: true, seen)
        seen.camera.mediaChanged(aspect: nil, keepsWindow: true); seen.run(2)
        check("the next is music", room, held: false, seen)
        seen.camera.mediaChanged(aspect: 2.39, keepsWindow: false); seen.run(2)
        check("a film after music", film(494), held: true, seen)
        #expect(seen.camera.leave(still: nil)); seen.run(2)
        check("back to the room", room, held: false, seen)

        let kept = FlightRig()
        kept.camera.enter(RoomCue(keepsWindow: true)); kept.hasMedia = true; kept.firstFrame = true
        #expect(!kept.camera.flight.isShaped && kept.way != nil, "only what is in the window moves")
        kept.camera.mediaChanged(aspect: nil, keepsWindow: true); kept.run(2)
        check("music starts", room, held: false, kept)

        let other = FlightRig()
        other.isFree = false
        other.camera.enter(RoomCue(aspect: 2.39))
        #expect(!other.camera.flight.isShaped && other.window.isOpaque && other.way?.moments.allSatisfy { $0.outline == nil } == true)
        other.opened(2.39); other.run(2)
        check("not ordinary", room, held: false, other)
        other.isFree = true; other.camera.windowFormChanged(); other.run(2)
        check("ordinary again, a film plays", film(494), held: true, other)
        other.isFree = false; #expect(other.camera.leave(still: nil)); other.run(2)
        check("closed while not ordinary", film(494), held: true, other)
        other.isFree = true; other.camera.windowFormChanged()
        check("ordinary again, nothing plays", room, held: false, other)
        #expect(other.window.frame == start && other.closes == 1)
    }

    @Test func reduceMotionGivesTheWindowItsSizeAtOnce() {
        let rig = FlightRig()
        rig.reduces = true
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        #expect(rig.window.frame.height == 664 && !rig.camera.flight.isShaped && rig.way?.moments.allSatisfy { $0.outline == nil } == true)
        rig.opened(16.0 / 9); rig.run(0.6)
        #expect(rig.ui.roomMove == nil && rig.traces.isEmpty, "\(rig.traces)")
    }

    // MARK: Interrupted

    @Test func whateverInterruptsTheWayLeavesAnOrdinaryWindow() {
        let cases: [(String, @MainActor (FlightRig) -> Void)] = [
            ("a command", { $0.camera.finish() }),
            ("another form", { $0.isFree = false; $0.window.setFrame(NSRect(x: 0, y: 0, width: 1500, height: 900), display: false); $0.camera.windowFormChanged() }),
            ("another form that nobody told of", { $0.isFree = false; $0.window.setFrame(NSRect(x: 0, y: 0, width: 1500, height: 900), display: false); $0.pass(0.02) }),
        ]
        for (name, interrupt) in cases {
            for leaves in [false, true] {
                let rig = FlightRig()
                if leaves { rig.play(2.39); _ = rig.camera.leave(still: nil) } else { rig.camera.enter(RoomCue(aspect: 2.39)); rig.opened(2.39) }
                rig.pass(0.2)
                #expect(rig.camera.flight.isShaped)
                interrupt(rig)
                #expect(!rig.camera.flight.isShaped && rig.window.isOpaque && rig.window.backgroundColor != .clear && rig.canvas.layer?.masksToBounds == false, "\(name), \(leaves)")
                rig.run(2)
                #expect(rig.traces.isEmpty && rig.ui.roomMove == nil, "\(name), \(leaves): \(rig.traces)")
                if rig.isFree { #expect(rig.window.frame.height == (leaves ? 760 : 494), "\(name), \(leaves)") } else { #expect(rig.window.frame.width == 1500, "\(name): it keeps the frame it was given") }
            }
        }
    }

    /// The window is on screen (all but transparent), so that the camera moves it, and every way of taking it goes through the real window.
    @Test(.timeLimit(.minutes(2))) func theSystemAndTheUserFindAnOrdinaryWindow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-flight-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let controller = FlayerWindowController(session: FlayerSession(controller: c), frames: .init(save: { _, _ in }, recall: { _, _ in }, follow: { _, _ in }))
        let window = try #require(controller.window as? FlayerWindow), camera = try #require(controller.camera), session = controller.session
        let screen = try #require(NSScreen.main).visibleFrame, note = Notification(name: NSWindow.willMoveNotification, object: window)
        window.alphaValue = 0.02; window.ignoresMouseEvents = true
        controller.isSeen = { true }
        defer { window.orderOut(nil) }
        let ways: [(String, @MainActor () -> Void)] = [
            ("drag", { controller.windowWillMove(note) }), ("edge", { controller.windowWillStartLiveResize(note) }), ("yellow button", { controller.windowWillMiniaturize(note) }),
            ("title bar, twice", { window.zoom(nil) }), ("full screen", { controller.windowWillEnterFullScreen(note); controller.windowDidFailToEnterFullScreen(window) }),
            ("mini", { controller.perform(.toggleMini) }), ("closed", { controller.windowWillClose(note) }), ("out of sight", { window.orderOut(nil); controller.windowDidChangeOcclusionState(note) })]
        for (name, take) in ways {
            // In this order: the system moves a window that comes to the screen, with 台前调度 for one.
            window.orderFrontRegardless()
            window.setFrame(NSRect(x: screen.minX + 60, y: screen.minY + 40, width: 1000, height: 700), display: false)
            camera.enter(RoomCue(aspect: 2.39))
            #expect(camera.flight.isShaped && !window.isOpaque, "\(name)")
            session.model.phase = .playing
            session.model.media = FlayerMediaInfo(title: "", engine: .mpv, renderer: "gpu")
            c.firstFrame.setDisplaySize(CGSize(width: 2390, height: 1000))
            try await Task.sleep(for: .milliseconds(120))
            #expect(camera.flight.isShaped && window.backgroundColor == .clear, "\(name): the canvas turned black for the film, the window did not")
            take()
            #expect(!camera.flight.isShaped && camera.flight.trajectory == nil && window.isOpaque && window.backgroundColor != .clear, "\(name)")
            #expect(window.contentView?.layer?.masksToBounds == false && window.contentView?.layer?.cornerRadius == 0 && window.hasShadow, "\(name)")
            if ["drag", "edge", "yellow button", "full screen"].contains(name) { #expect(window.frame.size == NSSize(width: 1000, height: 418), "\(name): \(window.frame)") }
            // Back to where the next one begins.
            if window.isZoomed { window.zoom(nil) }
            if session.ui.isMiniMode { controller.perform(.toggleMini) }
            session.model.media = nil; session.model.phase = .idle
            for _ in 0..<50 { await Task.yield() }
            camera.finish()
            #expect(session.ui.roomMove == nil && !camera.flight.isShaped, "\(name)")
        }
        await c.shutdown(); c.library.close()
    }

    /// The system calls nobody for a window that cannot be seen; the way ends by the clock.
    @Test(.timeLimit(.minutes(1))) func theWayEndsWithoutASingleFrame() async throws {
        let rig = FlightRig()
        rig.camera.clock = { CACurrentMediaTime() }
        rig.play()
        rig.camera.clock = { CACurrentMediaTime() }
        #expect(rig.camera.leave(still: nil))
        for _ in 0..<150 where rig.ui.roomMove != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rig.ui.roomMove == nil && rig.closes == 1 && rig.window.frame.height == 760 && rig.traces.isEmpty, "\(rig.traces)")
    }

    /// The film's thread answers late, because the pages took their time: the way begins then, and nothing of it is over by the time it shows.
    @Test func theWayBeginsWhenItIsHandedOver() throws {
        let rig = FlightRig()
        rig.play()
        var waiting: ((@escaping () -> Void) -> Void)?
        rig.rests = { waiting = $0 }
        let asked = rig.now
        #expect(rig.camera.leave(still: nil))
        #expect(!rig.camera.flight.isShaped)
        rig.now += 0.08
        rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false)
        let go = try #require(waiting)
        go({})
        let way = try #require(rig.way)
        #expect(way.begins == asked + 0.08 && rig.camera.flight.isShaped && way.moments[0].progress == 1, "\(way.begins - asked) \(way.moments[0].progress)")
        #expect(way.moments[Int(RoomCamera.readying * 120) - 1].progress == 1 && way.moments[24].progress < 1)
        rig.rests = { $0({}) }
        rig.run(2)
        #expect(rig.ui.roomMove == nil && rig.closes == 1 && rig.traces.isEmpty, "\(rig.traces)")
    }

    /// The film's queue does nothing between the first and the last change of the window, and the main thread never waits for it.
    @Test(.timeLimit(.minutes(1))) func theFilmStandsStillWhileTheWindowChanges() async throws {
        let film = DispatchQueue(label: "film"), rest = MPVDrawingRest()
        let rig = FlightRig()
        rig.camera.clock = { CACurrentMediaTime() }
        rig.play(2.39)
        final class Log: @unchecked Sendable { let lock = NSLock(); var drawn = 0; func draw() { lock.lock(); drawn += 1; lock.unlock() }; var count: Int { lock.lock(); defer { lock.unlock() }; return drawn } }
        let log = Log()
        var landings = 0, during: [Int] = [], asked = 0
        rig.rests = { work in
            asked += 1
            rest.enqueue(on: film, canDraw: true, limit: .milliseconds(100), dispatch: MPVDrawingRest.dispatchOnMain, waitEnded: nil) { done in
                let shaped = rig.camera.flight.isShaped, before = log.count
                for _ in 0..<5 { film.async { log.draw() } }
                usleep(20_000)
                during.append(log.count - before)
                work(done)
                if shaped, !rig.camera.flight.isShaped { landings += 1 }
            }
        }
        let began = CACurrentMediaTime()
        #expect(rig.camera.leave(still: nil))
        #expect(CACurrentMediaTime() - began < 0.05 && rig.way != nil && !rig.camera.flight.isShaped, "nobody waited")
        for _ in 0..<150 where rig.ui.roomMove != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(asked == 2 && landings == 1 && during == [0, 0], "\(asked) \(landings) \(during)")
        #expect(rig.window.frame.height == 760 && rig.traces.isEmpty && rig.closes == 1, "\(rig.traces)")
    }

    // MARK: The lights

    /// The player's side is told twice, whatever number of pictures the way has, and its host carries the fade.
    @Test func theControlsAreNotToldOfEveryPicture() throws {
        for isAlone in [true, false] {
            let rig = FlightRig()
            rig.isAlone = isAlone
            var told = 0
            rig.ui.roomLights.applies = { _ in }
            let ear = rig.ui.roomLights.objectWillChange.sink { told += 1 }
            defer { ear.cancel() }
            rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.opened(16.0 / 9)
            let way = try #require(rig.way)
            for beat in way.beats where beat < way.ends - 0.01 { rig.pass(beat - rig.now + 0.0001) }
            #expect(told == 1 && rig.ui.roomLights.light.player == 1, "alone \(isAlone): \(told)")
            #expect((rig.player.layer?.animation(forKey: "way.opacity") != nil) == isAlone)
            rig.run(2)
            #expect(told == 1 && rig.traces.isEmpty && rig.ui.roomLights.current == .film)
            #expect(rig.camera.leave(still: nil))
            let back = try #require(rig.way)
            #expect((rig.player.layer?.animation(forKey: "way.opacity") != nil) == isAlone)
            for beat in back.beats { rig.pass(beat - rig.now + 0.0001) }
            rig.run(2)
            #expect(told == 2 && rig.traces.isEmpty && rig.ui.roomLights.current == .room, "alone \(isAlone): \(told)")
        }
    }

    /// The controls are released in the dark and lit once, the window buttons with them; both also when the film's picture comes late.
    @Test func theControlsAndTheWindowButtonsLightUpTogether() throws {
        for isAlone in [true, false] { for isSlow in [false, true] {
            let what: Comment = "alone \(isAlone), slow \(isSlow)", rig = FlightRig()
            rig.isAlone = isAlone
            func buttons() -> Double? {
                ((RoomFlight.buttons(of: rig.window)?.layer?.animation(forKey: "way.opacity") as? CAKeyframeAnimation)?.values as? [Double])?.last
            }
            rig.camera.enter(RoomCue(aspect: 16.0 / 9))
            rig.hasMedia = true; rig.firstFrame = !isSlow; rig.aspect = 16.0 / 9
            rig.camera.mediaChanged(aspect: rig.aspect, keepsWindow: false)
            let way = try #require(rig.way)
            func upTo(_ progress: Double) throws { rig.pass(try #require(way.time(of: progress, from: way.begins)) + 0.004 - rig.now) }
            try upTo(0.80)
            #expect(rig.ui.controlsHeld && buttons() == 0, what)
            try upTo(0.855)
            #expect(rig.ui.controlsHeld == isSlow && rig.ui.roomLights.light.player == 0 && buttons() == 0, what)
            try upTo(0.875)
            #expect(rig.ui.roomLights.light.player == 1 && rig.ui.roomLights.current.player == 0 && buttons() == (isSlow ? 0 : 1), what)
            try upTo(0.95)
            rig.firstFrame = true
            rig.pass(0.01)
            #expect(!rig.ui.controlsHeld && rig.ui.roomMove == .entering && rig.camera.flight.trajectory != nil && buttons() == 1, what)
            // The film says its shape only now: the way is another one, and the buttons still come, without a jump.
            rig.aspect = 2.39
            rig.pass(0.01)
            #expect(buttons() == 1, what)
            let values = try #require((RoomFlight.buttons(of: rig.window)?.layer?.animation(forKey: "way.opacity") as? CAKeyframeAnimation)?.values as? [Double])
            #expect(isSlow ? values[0] < 0.2 : values[0] > 0.3, "\(what): \(values[0])")
            #expect(zip(values, values.dropFirst()).allSatisfy { abs($0 - $1) < 0.08 }, what)
            rig.run(2)
            #expect(rig.ui.roomMove == nil && rig.traces.isEmpty, what)
        } }
    }

    /// One fade and no more, where nothing is to move: SwiftUI is told once each way, and what fades at the host does not fade in SwiftUI.
    @Test func reduceMotionFadesTheControlsOnce() throws {
        for isAlone in [true, false] {
            let rig = FlightRig()
            rig.reduces = true; rig.isAlone = isAlone
            var told: [Double] = []
            rig.ui.roomLights.applies = { _ in }
            let ear = rig.ui.roomLights.$light.dropFirst().sink { told.append($0.player) }
            defer { ear.cancel() }
            rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.opened(16.0 / 9)
            for _ in 0..<11 { rig.pass(1.0 / 60); #expect(rig.ui.controlsHeld && rig.player.layer?.animation(forKey: "way.opacity") == nil) }
            rig.run(1)
            #expect(told == [1] && !rig.ui.controlsHeld && rig.ui.roomMove == nil, "alone \(isAlone): \(told)")
            #expect(rig.camera.leave(still: nil))
            for _ in 0..<8 {
                rig.pass(1.0 / 60)
                #expect((rig.player.layer?.animation(forKey: "way.opacity") != nil) == isAlone && rig.ui.roomLights.light.player == (isAlone ? 1 : 0))
            }
            rig.run(1)
            #expect(told == [1, 0] && rig.traces.isEmpty, "alone \(isAlone): \(told)")
        }
    }

    // MARK: The controls go out with the order to go back

    /// What the window server shows of a layer now, by what it has been given.
    private func brightness(_ layer: CALayer?, _ rig: FlightRig) -> Double {
        guard let layer else { return .nan }
        guard let keys = layer.animation(forKey: "way.opacity") as? CAKeyframeAnimation else {
            // What is left of a fade when the way is over (`giveControlsBack`).
            guard let rest = layer.animation(forKey: "opacity") as? CABasicAnimation, let from = rest.fromValue as? Double, let to = rest.toValue as? Double else { return Double(layer.opacity) }
            let passed = rig.now - layer.convertTime(rest.beginTime, to: nil)
            return passed < rest.duration ? from + (to - from) * max(passed, 0) / rest.duration : Double(layer.opacity)
        }
        guard let values = keys.values as? [Double], values.count > 1 else { return .nan }
        let place = min(max((rig.now - layer.convertTime(keys.beginTime, to: nil)) / keys.duration, 0), 1) * Double(values.count - 1), n = min(Int(place), values.count - 2)
        return values[n] + (values[n + 1] - values[n]) * (place - Double(n))
    }
    /// The controls as they are seen: the transparency of their host and SwiftUI's.
    private func controls(_ rig: FlightRig) -> Double { brightness(rig.player.layer, rig) * rig.ui.roomLights.light.player }
    private func buttons(_ rig: FlightRig) -> Double { brightness(RoomFlight.buttons(of: rig.window)?.layer, rig) }
    /// No refresh takes more than its part of the fade.
    private static let stride = RoomWay.slice / RoomFlight.fade + 0.02

    /// What removes itself when it is over is there to be looked at only in a window on the screen, and while the window server's own clock,
    /// which goes on during the test, has not come to it.
    private func shownAhead(_ rig: FlightRig) { shown(rig); rig.now = CACurrentMediaTime() + 3600 }

    /// A rig whose film's thread answers when the test says so.
    private func waitingRig(isShown: Bool = false) -> (FlightRig, go: () -> Void) {
        final class Held { var work: ((@escaping () -> Void) -> Void)? }
        let rig = FlightRig(), held = Held()
        if isShown { shownAhead(rig) }
        rig.play()
        rig.rests = { held.work = $0 }
        return (rig, { rig.rests = { $0({}) }; held.work?({}) })
    }

    @Test func theControlsAreOutBeforeTheWayBackBegins() throws {
        let (rig, go) = waitingRig(), ordered = rig.now
        var wasGiven = false
        rig.onPause = { wasGiven = rig.player.layer?.animation(forKey: "way.opacity") != nil && RoomFlight.buttons(of: rig.window)?.layer?.animation(forKey: "way.opacity") != nil }
        #expect(rig.camera.leave(still: nil) && wasGiven, "before anything that takes time")
        let layer = try #require(rig.player.layer), keys = try #require(layer.animation(forKey: "way.opacity") as? CAKeyframeAnimation)
        #expect(abs(keys.beginTime - layer.convertTime(ordered, from: nil)) < 1e-6)
        for (passed, left) in [(0.0, 1.0), (0.02, 0.75), (0.04, 0.5), (0.06, 0.25), (0.084, 0), (0.12, 0)] {
            rig.now = ordered + passed
            #expect(abs(controls(rig) - left) < 0.01 && abs(buttons(rig) - left) < 0.01, "after \(passed): \(controls(rig)) \(buttons(rig))")
        }
        #expect(!rig.camera.flight.isShaped, "nothing has moved")
        go()
        #expect(rig.camera.flight.isShaped && rig.way?.begins == rig.now)
        // The controls stay out. The buttons come up again with the pages, once.
        var last = 0.0
        for _ in 0..<100 {
            #expect(controls(rig) == 0)
            let now = buttons(rig)
            #expect(now >= last - 0.001 && now - last < 0.2, "\(last) \(now)")
            last = now
            rig.pass(RoomWay.slice)
        }
        #expect(last > 0.95, "\(last)")
        rig.run(2)
        #expect(rig.traces.isEmpty && rig.ui.roomMove == nil, "\(rig.traces)")
    }

    /// The film's thread answers at once: the fade goes on under the way, no faster and from where it is.
    @Test func handedOverEarlyTheFadeGoesOn() throws {
        let (rig, go) = waitingRig()
        #expect(rig.camera.leave(still: nil))
        rig.now += 0.03
        let before = (controls(rig), buttons(rig))
        go()
        #expect(abs(controls(rig) - before.0) < 0.01 && abs(buttons(rig) - before.1) < 0.01 && before.0 > 0.6)
        rig.now += 0.051
        #expect(controls(rig) < 0.01 && buttons(rig) < 0.01)
    }

    /// Beside a notice that stays SwiftUI fades them, from the same moment.
    @Test func besideANoticeTheControlsGoOutWithTheOrderAsWell() throws {
        let (rig, _) = waitingRig()
        rig.isAlone = false
        #expect(rig.camera.leave(still: nil))
        #expect(rig.ui.roomLights.light.player == 0 && rig.player.layer?.animation(forKey: "way.opacity") == nil && !rig.camera.flight.isShaped)
        rig.now += 0.09
        #expect(buttons(rig) < 0.01)
    }

    @Test func aNoticeThatComesUpMeanwhileDoesNotBringTheControlsBack() throws {
        let (rig, go) = waitingRig()
        #expect(rig.camera.leave(still: nil))
        rig.now += 0.09
        rig.isAlone = false
        // SwiftUI fades from what it had: its light may go out only while the host is still dark.
        var hosts: [Double] = []
        let ear = rig.ui.roomLights.$light.dropFirst().sink { next in
            MainActor.assumeIsolated { if next.player == 0, rig.ui.roomLights.light.player == 1 { hosts.append(self.brightness(rig.player.layer, rig)) } }
        }
        defer { ear.cancel() }
        go()
        for _ in 0..<30 { #expect(controls(rig) < 0.01); rig.pass(RoomWay.slice) }
        #expect(hosts.count == 1 && hosts.allSatisfy { $0 < 0.01 }, "\(hosts)")
    }

    /// Before anything moved, while the window stands ready, and later: they come back from where they are, and all the way.
    @Test(arguments: [0.02, 0.06, 0.1, 0.16, 0.19, 0.25, 0.4]) func turnedRoundTheControlsComeBackFromWhereTheyAre(after: Double) throws {
        let (rig, go) = waitingRig(isShown: true)
        defer { rig.window.orderOut(nil) }
        #expect(rig.camera.leave(still: nil))
        if after > 0.12 { rig.now += 0.12; go(); rig.pass(after - 0.12) } else { rig.now += after }
        let before = (controls(rig), buttons(rig))
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        rig.opened(16.0 / 9)
        if after <= 0.12 { go() }
        #expect(abs(controls(rig) - before.0) < Self.stride, "\(before) \(controls(rig))")
        // Down with the way while it still leads back, then up, once. The window buttons come from the room's to the film's.
        var last = (controls(rig), buttons(rig)), rises = false
        for n in 0..<240 {
            rig.pass(RoomWay.slice)
            guard rig.way != nil else { break }
            let now = (controls(rig), buttons(rig))
            #expect(abs(now.0 - last.0) < 0.2 && now.0 - last.0 < Self.stride && abs(now.1 - last.1) < 0.2, "\(n): \(last) \(now)")
            #expect(!rises || now.0 >= last.0 - 0.001, "\(n): \(last) \(now)")
            if now.0 > last.0 + 0.001 { rises = true }
            last = now
        }
        #expect(last.0 > 0.99 && last.1 > 0.99, "\(last)")
        rig.run(2)
        #expect(controls(rig) == 1 && rig.traces.isEmpty && rig.ui.roomLights.current == .film, "\(rig.traces)")
    }

    @Test func leftOnTheWayInTheControlsGoOutFromWhereTheyAre() throws {
        let rig = FlightRig()
        rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.opened(16.0 / 9)
        let way = try #require(rig.way)
        for progress in [0.88, 0.95] { rig.pass(try #require(way.time(of: progress, from: way.begins)) - rig.now) }
        let before = (controls(rig), buttons(rig))
        #expect(before.0 > 0.3 && before.0 < 0.8)
        #expect(rig.camera.leave(still: nil))
        #expect(abs(controls(rig) - before.0) < 0.02 && abs(buttons(rig) - before.1) < 0.02, "\(before) \(controls(rig)) \(buttons(rig))")
        var last = before.0
        for _ in 0..<12 {
            rig.pass(RoomWay.slice)
            let now = controls(rig)
            #expect(now <= last + 0.001 && last - now < Self.stride, "\(last) \(now)")
            last = now
        }
        #expect(last == 0)
    }

    /// Whatever takes the window, whenever: the controls are out until the room is there, and lit in the next film.
    @Test func interruptedAtOnceNothingIsLeftDark() throws {
        for (passed, takesForm) in [(0.03, false), (0.03, true), (0.14, false), (0.14, true)] {
            let what: Comment = "after \(passed), another form \(takesForm)", (rig, go) = waitingRig()
            #expect(rig.camera.leave(still: nil))
            if passed > 0.12 { rig.now += 0.12; go(); rig.pass(passed - 0.12) } else { rig.now += passed }
            if takesForm {
                rig.isFree = false; rig.camera.windowFormChanged()
                if passed > 0.12 { #expect(rig.ui.roomMove == .leaving && rig.ui.roomLights.current.player == 0, "\(what): they were out") }
                go(); rig.run(2)
                rig.isFree = true; rig.camera.windowFormChanged()
            } else { rig.camera.finish(); go() }
            #expect(rig.ui.roomMove == nil && rig.closes == 1 && rig.traces.isEmpty, "\(what): \(rig.traces)")
            #expect(rig.player.layer?.opacity == 1 && rig.player.layer?.animationKeys() == nil, what)
            rig.play()
            #expect(controls(rig) == 1 && rig.traces.isEmpty, "\(what): \(rig.traces)")
        }
        let unseen = FlightRig()
        unseen.play(); unseen.isSeen = false
        #expect(!unseen.camera.leave(still: nil))
        #expect(controls(unseen) == 1 && unseen.traces.isEmpty, "the caller closes at once")
    }

    /// Reduce Motion: one fade with the pages, as long as theirs.
    @Test func reduceMotionFadesTheControlsWithThePages() throws {
        let rig = FlightRig()
        rig.reduces = true
        rig.play()
        #expect(rig.camera.leave(still: nil))
        let way = try #require(rig.way), given = (rig.player.layer?.animation(forKey: "way.opacity") as? CAKeyframeAnimation)?.values as? [Double]
        #expect(given == way.moments.map(\.light.player) && !rig.camera.flight.isPutOut)
    }

    /// The way to a film that has no picture yet can be over before the controls are back, and full screen takes the window at any time.
    /// It ends all the same; they go on by themselves.
    @Test(arguments: [(0.02, false), (0.06, false), (0.09, false), (0.16, true)]) func turnedRoundAtOnceTheControlsOutlastTheWay(after: Double, isTaken: Bool) throws {
        let (rig, go) = waitingRig(isShown: true), still = RoomStageTests.bitmap(320, 180)
        defer { rig.window.orderOut(nil) }
        #expect(rig.camera.leave(still: still))
        // Full screen takes a window that has been handed over; nothing of it has moved yet.
        if isTaken { rig.now += 0.12; go(); rig.pass(after - 0.12) } else { rig.now += after }
        let before = (controls(rig), buttons(rig))
        rig.camera.enter(RoomCue(still: still, aspect: 16.0 / 9)); rig.firstFrame = false
        rig.camera.mediaChanged(aspect: rig.aspect, keepsWindow: false)
        if !isTaken { go() }
        if isTaken {
            #expect(rig.ui.roomMove == .entering && rig.camera.flight.isShaped)
            rig.isFree = false; rig.camera.windowFormChanged()
            #expect(rig.ui.roomMove == .entering && !rig.camera.flight.isShaped, "it has landed and not arrived")
        }
        var last = before, landed: Double?
        for n in 1...30 {
            rig.pass(RoomWay.slice)
            if rig.way == nil, landed == nil { landed = Double(n) * RoomWay.slice }
            let now = (controls(rig), buttons(rig))
            #expect(abs(now.0 - last.0) < Self.stride && abs(now.1 - last.1) < Self.stride, "\(n), landed \(landed ?? -1): \(last) \(now)")
            last = now
        }
        #expect((landed ?? 1) < 0.05 && last == (1, 1), "\(landed ?? -1) \(last)")
        let rests = [rig.player.layer, RoomFlight.buttons(of: rig.window)?.layer].compactMap { $0?.animation(forKey: "opacity") }
        #expect(rests.allSatisfy(\.isRemovedOnCompletion) && rig.traces.isEmpty && !rig.camera.flight.isPutOut)
    }

    enum Before: CaseIterable { case leftInTheDark, besideANotice, turnedRound }
    /// Whatever was put out before, at the film the window buttons are the controls' own again, also while its shape is still being taken.
    @Test(arguments: Before.allCases) func atTheNextFilmNothingIsHeldBack(before: Before) throws {
        let (rig, go) = before == .leftInTheDark ? (FlightRig(), {}) : waitingRig(isShown: true)
        func progress() -> Double { rig.way?.moment(at: rig.now).progress ?? 1 }
        defer { rig.window.orderOut(nil) }
        if before == .leftInTheDark {
            shownAhead(rig)
            rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.opened(16.0 / 9)
            while progress() < 0.6 { rig.pass(RoomWay.slice) }
        }
        rig.isAlone = before != .besideANotice
        #expect(rig.camera.leave(still: nil))
        #expect(rig.camera.flight.isPutOut == (before != .leftInTheDark), "nothing was lit")
        rig.now += 0.09; go()
        for _ in 0..<200 where progress() > (before == .turnedRound ? 0.95 : 0.15) { rig.pass(RoomWay.slice) }
        #expect(rig.ui.roomMove == .leaving && rig.camera.flight.isPutOut == (before == .turnedRound))
        rig.isAlone = true
        rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.firstFrame = false
        for _ in 0..<400 where rig.ui.roomMove != nil {
            // Its shape is known late, its picture later still.
            if progress() > 0.99 { rig.aspect = 2.39 }
            rig.pass(RoomWay.slice)
        }
        #expect(rig.ui.roomMove == nil && rig.way != nil, "the camera is there, the shape is not")
        #expect(!rig.camera.flight.isPutOut && !rig.ui.controlsHeld)
        for _ in 0..<11 { rig.pass(RoomWay.slice) }
        #expect(rig.way != nil && buttons(rig) == 1 && controls(rig) == 1, "\(buttons(rig)) \(controls(rig))")
        rig.firstFrame = true; rig.run(2)
        #expect(rig.traces.isEmpty, "\(rig.traces)")
    }

    /// With the controls hidden there is nothing to put out: the window buttons are dark until the pages bring them.
    @Test func hiddenWindowButtonsAreNotSeenOnTheWayBack() throws {
        let (rig, go) = waitingRig()
        rig.showsControls = false
        RoomFlight.buttons(of: rig.window)?.alphaValue = 0
        CATransaction.flush()
        #expect(rig.camera.leave(still: nil))
        for n in 0..<12 { #expect(buttons(rig) == 0, "\(n): \(buttons(rig))"); rig.now += RoomWay.slice }
        go()
        for n in 0..<100 {
            let most = try #require(rig.way).moment(at: rig.now).buttonsOfTheRoom
            #expect(buttons(rig) <= most + 0.001, "\(n): \(buttons(rig)) \(most)")
            rig.pass(RoomWay.slice)
        }
        #expect(buttons(rig) > 0.95)
    }

    /// The window buttons fade by themselves when the controls come and go. Ordered back meanwhile they go out from what is seen of them.
    @Test(arguments: [(false, false), (true, false), (false, true), (true, true)]) func buttonsThatAreFadingGoOutFromWhatIsSeen(comes: Bool, reduces: Bool) async throws {
        let rig = FlightRig()
        rig.camera.clock = { CACurrentMediaTime() }
        shown(rig); defer { rig.window.orderOut(nil) }
        rig.play()
        rig.reduces = reduces
        let buttons = try #require(RoomFlight.buttons(of: rig.window)), layer = try #require(buttons.layer)
        buttons.alphaValue = comes ? 0 : 1
        CATransaction.flush()
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 20; NSAnimationContext.current.timingFunction = CAMediaTimingFunction(name: .linear)
        buttons.animator().alphaValue = comes ? 1 : 0
        NSAnimationContext.endGrouping()
        #expect(layer.opacity == (comes ? 1 : 0), "the layer has the end of it at once")
        for _ in 0..<200 where !(0.05...0.95).contains(layer.presentation()?.opacity ?? 0) { try await Task.sleep(for: .milliseconds(20)) }
        let seen = Double(try #require(layer.presentation()?.opacity))
        #expect((0.05...0.95).contains(seen), "\(seen)")
        #expect(rig.camera.leave(still: nil))
        let given = try #require((layer.animation(forKey: "way.opacity") as? CAKeyframeAnimation)?.values as? [Double])
        #expect(abs(given[0] - seen) < 0.2, "\(seen) \(given[0])")
        rig.camera.finish()
    }

    /// Lit less than half they take no press, also where the camera is nearly at the film.
    @Test func controlsThatComeBackTakeAPressOnceTheyAreSeen() throws {
        let (rig, presses) = hostedRig()
        shown(rig); defer { rig.window.orderOut(nil) }
        rig.play(2.39)
        #expect(rig.camera.leave(still: nil))
        rig.pass(0.075)
        rig.camera.enter(RoomCue(aspect: 2.39)); rig.opened(2.39)
        rig.window.layoutIfNeeded()
        #expect(rig.camera.flight.isShaped && (rig.way?.moment(at: rig.now).light.player ?? 0) > 0.8, "\(rig.way?.moment(at: rig.now).light.player ?? 0)")
        try click(at: try seen(rig.player.convert(Controls.middle, to: nil), rig), in: rig.window)
        #expect(presses.made.isEmpty)
        for _ in 0..<100 where controls(rig) < 0.6 { rig.pass(RoomWay.slice) }
        rig.window.layoutIfNeeded()
        try click(at: try seen(rig.player.convert(Controls.middle, to: nil), rig), in: rig.window)
        #expect(presses.made == ["play"] && rig.camera.flight.isShaped, "\(presses.made)")
    }

    // MARK: What the review found

    /// The ground over a film that plays is out of sight and transparent as well: it is there again before the way back is with the window
    /// server, and must not be seen then.
    @Test func theGroundIsNotSeenBeforeTheWayBackBegins() throws {
        for isSlow in [false, true] {
            let rig = FlightRig()
            rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180), aspect: 16.0 / 9))
            rig.hasMedia = true; rig.firstFrame = !isSlow; rig.aspect = 16.0 / 9
            rig.camera.mediaChanged(aspect: rig.aspect, keepsWindow: false); rig.run(2)
            if isSlow { #expect(rig.view.whole == 1 && !rig.view.isHidden); rig.firstFrame = true; rig.run(0.5) }
            #expect(rig.view.isHidden && rig.view.whole == 0, "slow \(isSlow): \(rig.view.whole)")
            var waiting: ((@escaping () -> Void) -> Void)?
            rig.rests = { waiting = $0 }
            #expect(rig.camera.leave(still: RoomStageTests.bitmap(320, 180)))
            #expect(!rig.view.isHidden && !rig.view.isFlying && rig.view.whole == 0, "slow \(isSlow): \(rig.view.whole)")
            rig.now += 0.09; rig.camera.mediaChanged(aspect: rig.aspect, keepsWindow: false)
            #expect(rig.view.whole == 0)
            let go = try #require(waiting)
            go({})
            #expect(rig.view.isFlying && rig.way?.moments[0].whole == 0)
        }
    }

    /// Full screen keeps the window's size, so the way does not end in the one transaction that gives it its frame. A layer that is hidden
    /// outside of one fades what it showed at rest: the room, once more over the film.
    @Test(arguments: [true, false]) func theGroundIsGoneAtOnceWhenTheFilmHasTheWindow(isFullScreen: Bool) throws {
        let rig = FlightRig(), ground = try #require(rig.view.layer)
        // Nothing fades by itself in a window that has never been on the screen.
        shown(rig); CATransaction.flush()
        rig.isFree = !isFullScreen
        rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180), aspect: 16.0 / 9))
        rig.opened(16.0 / 9); rig.run(2)
        #expect(rig.view.isHidden && rig.view.whole == 0 && rig.ui.roomMove == nil)
        #expect((ground.animationKeys() ?? []).isEmpty, "\(ground.animationKeys() ?? [])")
        #expect(rig.camera.leave(still: nil) && !rig.view.isHidden)
        #expect(ground.animation(forKey: kCATransition) == nil, "nor does it fade in by itself")
    }

    /// The main thread is held up for half a second before the way is handed over: nothing has moved by then, and nothing jumps back.
    @Test func nothingMovesBeforeTheWayIsHandedOver() throws {
        let rig = FlightRig()
        rig.play()
        var waiting: ((@escaping () -> Void) -> Void)?
        rig.rests = { waiting = $0 }
        #expect(rig.camera.leave(still: nil))
        for _ in 0..<5 { rig.now += 0.1; rig.camera.mediaChanged(aspect: 16.0 / 9, keepsWindow: false) }
        #expect(rig.ui.roomLights.current.pages == 0 && rig.ui.roomLights.light.player == 1 && !rig.camera.flight.isShaped, "\(rig.ui.roomLights.current)")
        let go = try #require(waiting)
        go({})
        #expect(rig.way?.begins == rig.now && rig.way?.moments[0].progress == 1)
        rig.rests = { $0({}) }
        rig.run(2)
        #expect(rig.ui.roomMove == nil && rig.closes == 1 && rig.traces.isEmpty, "\(rig.traces)")
    }

    /// The film's first picture comes between the last two beats. The time before it was without it: the still is whole then, and gives way
    /// from there.
    @Test func aPictureThatComesLateStillDissolves() throws {
        let rig = FlightRig()
        rig.camera.enter(RoomCue(still: RoomStageTests.bitmap(320, 180), aspect: 16.0 / 9))
        rig.hasMedia = true; rig.aspect = 16.0 / 9
        rig.camera.mediaChanged(aspect: rig.aspect, keepsWindow: false)
        let way = try #require(rig.way), last = way.beats.suffix(2)
        rig.pass(try #require(last.first) - rig.now + 0.001)
        #expect(rig.camera.cover == 1)
        rig.firstFrame = true
        rig.pass(try #require(last.last) - rig.now + 0.05)
        #expect(rig.camera.cover == 1 && !rig.view.isHidden, "\(rig.camera.cover)")
        rig.pass(0.1)
        #expect(rig.camera.cover > 0.3 && rig.camera.cover < 0.7, "\(rig.camera.cover)")
        rig.pass(0.2)
        #expect(rig.camera.cover == 0 && rig.view.isHidden && rig.ui.roomMove == nil)
    }

    /// Half way back another film is chosen that has no still: the ground goes to black for it, as for any such film, and gradually.
    @Test(arguments: [true, false]) func turnedRoundForAFilmWithoutAStillTheGroundGoesDark(hadStill: Bool) throws {
        let rig = FlightRig()
        rig.play(16.0 / 9)
        #expect(rig.camera.leave(still: hadStill ? RoomStageTests.bitmap(320, 180) : nil))
        rig.pass(0.25)
        let old = try #require(rig.way), before = try #require(old.moment(at: rig.now).pose?.veil)
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        let veils = try #require(rig.way).moments.map { $0.pose?.veil ?? 0 }
        #expect(abs(veils[0] - before) < 0.05 && (veils.max() ?? 0) > 0.99, "\(before) \(veils[0]) \(veils.max() ?? 0)")
        #expect(zip(veils, veils.dropFirst()).allSatisfy { abs($0 - $1) < 0.08 })
    }

    // MARK: The pointer

    /// What a page and the controls of the app are made of. The rows scroll; right of them the page is empty.
    private final class Presses { var made: [String] = [] }
    private struct Page: View {
        let presses: Presses
        static let corner = CGPoint(x: 300, y: 160), cell: CGFloat = 30, rows = 14, columns = 16
        static func middle(_ row: Int, _ column: Int) -> CGPoint { CGPoint(x: corner.x + (CGFloat(column) + 0.5) * cell, y: corner.y + (CGFloat(row) + 0.5) * cell) }
        static let empty = CGPoint(x: 1000, y: 300)
        var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(0..<30, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(0..<Self.columns, id: \.self) { column in
                                Button { presses.made.append("\(row)-\(column)") } label: { Color.blue.frame(width: Self.cell, height: Self.cell) }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .frame(width: Self.cell * CGFloat(Self.columns), height: Self.cell * CGFloat(Self.rows))
            .padding(.leading, Self.corner.x).padding(.top, Self.corner.y)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
    private struct Controls: View {
        let presses: Presses
        static let middle = CGPoint(x: 360, y: 220)
        var body: some View {
            Button { presses.made.append("play") } label: { Color.red.frame(width: 60, height: 30) }.buttonStyle(.plain)
                .padding(.leading, Self.middle.x - 30).padding(.top, Self.middle.y - 15)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
    private func hostedRig() -> (FlightRig, Presses) {
        let presses = Presses()
        let rig = FlightRig(pages: FlayerChromeHostingView(rootView: AnyView(Page(presses: presses))), player: FlayerChromeHostingView(rootView: AnyView(Controls(presses: presses))))
        rig.window.routes = { [unowned rig] in rig.camera.route($0, in: rig.window) }
        return (rig, presses)
    }

    /// Only a window on the screen hands a press on; this one is all but transparent.
    private func shown(_ rig: FlightRig) {
        rig.window.alphaValue = 0.02; rig.window.ignoresMouseEvents = true
        rig.window.orderFrontRegardless(); rig.window.layoutIfNeeded()
        // In this order: the system moves a window that comes to the screen, with 台前调度 for one, and here every point counts.
        rig.window.setFrame(NSRect(x: 100, y: 100, width: 1180, height: 760), display: false)
    }

    private func press(_ type: NSEvent.EventType = .leftMouseDown, at place: NSPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }
    private func click(at place: NSPoint, in window: NSWindow) throws {
        window.sendEvent(try press(at: place, in: window)); window.sendEvent(try press(.leftMouseUp, at: place, in: window))
    }

    private func hit(_ place: NSPoint, in window: NSWindow) -> NSView? { window.contentView?.superview?.hitTest(place) }

    /// Where a point of the window's content is seen now, by the outline that the window server has.
    private func seen(_ point: NSPoint, _ rig: FlightRig) throws -> NSPoint {
        let outline = try #require(rig.way?.moment(at: rig.now).outline), frame = rig.window.frame
        return NSPoint(x: point.x + outline.minX - frame.minX, y: point.y + outline.maxY - frame.maxY)
    }

    /// On the way back from a film higher than the room, and from one whose window was drawn wider: the row that is seen there acts, once,
    /// and the way goes on.
    @Test(arguments: [false, true]) func aPressIsForWhatIsSeenUnderThePointer(isWider: Bool) throws {
        let (rig, presses) = hostedRig()
        shown(rig); defer { rig.window.orderOut(nil) }
        rig.play(isWider ? 16.0 / 9 : 4.0 / 3)
        if isWider { rig.window.setFrame(NSRect(x: 40, y: 60, width: 1480, height: 833), display: false); rig.run(0.3) }
        #expect(rig.camera.leave(still: nil))
        rig.pass(0.55)
        rig.window.layoutIfNeeded()
        let begins = try #require(rig.way).begins
        func place(_ point: CGPoint) throws -> NSPoint { try seen(rig.pages.convert(point, to: nil), rig) }
        let row = try place(Page.middle(6, 8)), plain = rig.pages.convert(Page.middle(6, 8), to: nil)
        #expect(isWider ? abs(row.x - plain.x) > 25 : abs(row.y - plain.y) > 20, "\(row) \(plain)")
        try click(at: row, in: rig.window)
        #expect(presses.made == ["6-8"], "\(presses.made)")
        #expect(rig.camera.flight.isShaped && rig.way?.begins == begins && rig.ui.roomMove == .leaving, "the way goes on")
        for type in [NSEvent.EventType.leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseUp] {
            guard case .send(let event) = rig.camera.route(try press(type, at: row, in: rig.window), in: rig.window) else { Issue.record("\(type) is not sent"); continue }
            #expect(event.type == type && abs(event.locationInWindow.x - plain.x) < 0.01 && abs(event.locationInWindow.y - plain.y) < 0.01)
        }
        // An empty place of the page: nothing acts, and the window neither moves nor stops.
        let frame = rig.window.frame, empty = try place(Page.empty)
        #expect(!rig.window.isMovableByWindowBackground)
        rig.window.sendEvent(try press(at: empty, in: rig.window))
        rig.window.sendEvent(try press(.leftMouseDragged, at: NSPoint(x: empty.x + 40, y: empty.y + 30), in: rig.window))
        rig.window.sendEvent(try press(.leftMouseUp, at: NSPoint(x: empty.x + 40, y: empty.y + 30), in: rig.window))
        #expect(presses.made.count == 1 && rig.window.frame == frame && rig.camera.flight.isShaped && rig.way?.begins == begins)
        rig.run(2)
        #expect(rig.traces.isEmpty && rig.window.isMovableByWindowBackground, "\(rig.traces)")
        try click(at: rig.pages.convert(Page.middle(3, 2), to: nil), in: rig.window)
        #expect(presses.made == ["6-8", "3-2"], "at rest nothing is in between: \(presses.made)")
    }

    /// On the way in the controls take a press as soon as they can be seen, and none before; the way goes on either way.
    @Test func theControlsTakeAPressOnceTheyAreSeen() throws {
        let (rig, presses) = hostedRig()
        shown(rig); defer { rig.window.orderOut(nil) }
        rig.camera.enter(RoomCue(aspect: 2.39)); rig.opened(2.39)
        let way = try #require(rig.way)
        for (progress, acts) in [(0.5, false), (0.92, false), (0.97, true)] {
            rig.pass(try #require(way.time(of: progress, from: way.begins)) - rig.now)
            rig.window.layoutIfNeeded()
            try click(at: try seen(rig.player.convert(Controls.middle, to: nil), rig), in: rig.window)
            #expect(presses.made == (acts ? ["play"] : []), "at \(progress): \(presses.made)")
            #expect(rig.camera.flight.isShaped && rig.ui.roomMove == .entering, "at \(progress) the way goes on")
        }
        rig.run(2)
        #expect(rig.traces.isEmpty, "\(rig.traces)")
    }

    /// It is under the pointer until it has been let go; then the window is where the way ends, and that is what is remembered.
    @Test func aWindowButtonIsUnderThePointerThatPressedIt() throws {
        final class Target: NSObject { var frames: [NSRect] = [], act: () -> Void = {}; weak var window: NSWindow?
            @objc func go(_ sender: Any?) { act(); frames.append(window?.frame ?? .zero) } }
        for leaves in [true, false] { for settlesFirst in [true, false] {
            let what: Comment = "leaves \(leaves), the window is taken \(settlesFirst)", rig = FlightRig(), window = rig.window
            shown(rig)
            var following = "room", stored = window.frame
            let frames = FlayerWindowFrames(save: { window, _ in stored = window.frame }, recall: { _, _ in }, follow: { _, name in following = name })
            let ear = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: nil) { _ in MainActor.assumeIsolated { if !following.isEmpty { stored = window.frame } } }
            defer { NotificationCenter.default.removeObserver(ear); window.orderOut(nil) }
            rig.onHold = { FlayerWindowController.suspendFrameSaving($0, of: window, profile: "room", in: frames) }
            rig.standsAside = { [unowned rig] in if rig.holds.last != true { FlayerWindowController.suspendFrameSaving($0, of: window, profile: "room", in: frames) } }
            if leaves { rig.play(4.0 / 3); #expect(rig.camera.leave(still: nil)) } else { rig.camera.enter(RoomCue(aspect: 2.39)); rig.opened(2.39) }
            window.routes = { [unowned rig] in rig.camera.route($0, in: window) }
            rig.pass(0.4)
            let home = try #require(rig.way?.moments.last?.outline), room = stored
            let button = try #require(window.standardWindowButton(.miniaturizeButton)), target = Target()
            target.window = window; button.target = target; button.action = #selector(Target.go(_:))
            // What the app does before it is minimized, zoomed or made full screen (`settleWindow`).
            if settlesFirst { target.act = { window.putBack() } }
            let place = try seen(button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil), rig), onScreen = window.convertPoint(toScreen: place)
            window.sendEvent(try press(at: place, in: window))
            #expect(!rig.camera.flight.isShaped && rig.traces.isEmpty && window.frame.size == home.size && target.frames.isEmpty, "\(what): \(rig.traces)")
            let now = window.convertPoint(fromScreen: onScreen)
            #expect(hit(now, in: window) === button && window.frame != home, what)
            #expect(stored == (leaves ? home : room), "\(what): \(stored)")
            window.sendEvent(try press(.leftMouseUp, at: now, in: window))
            #expect(target.frames.count == 1 && (target.frames.first == home) == settlesFirst, "\(what): \(target.frames)")
            #expect(window.frame == home && stored == (leaves ? home : room) && following == (leaves ? "room" : ""), "\(what): \(window.frame), stored \(stored), \(following)")
        } }
    }

    /// Outside the pages and the controls: the window is an ordinary one, and dragged from there. The page that has come under the pointer
    /// takes nothing.
    @Test func theEmptyPartOfTheWindowIsDraggedFromWhereItIsPressed() throws {
        for isTitleBar in [false, true] {
            let (rig, presses) = hostedRig()
            shown(rig); defer { rig.window.orderOut(nil) }
            rig.play(4.0 / 3)
            #expect(rig.camera.leave(still: nil))
            rig.pass(isTitleBar ? 0.5 : 0.15)
            // The pages cannot be seen yet, so what is there is the film; a row of them will be there when the window is that of the room.
            let home = try #require(rig.way?.moments.last?.outline), row = Page.middle(6, 8)
            let onScreen = isTitleBar ? rig.window.convertPoint(toScreen: try seen(NSPoint(x: 200, y: rig.window.frame.height - 14), rig)) : NSPoint(x: home.minX + row.x, y: home.maxY - row.y)
            let press = rig.camera.route(try press(at: rig.window.convertPoint(fromScreen: onScreen), in: rig.window), in: rig.window)
            #expect(rig.traces.isEmpty && rig.window.frame == home && rig.ui.roomMove == nil, "\(rig.traces)")
            let event: NSEvent
            switch press {
            case .send(let sent): event = sent; #expect(isTitleBar, "a page got a press that was not for it")
            case .drag(let sent): event = sent; #expect(!isTitleBar && hit(sent.locationInWindow, in: rig.window)?.isDescendant(of: rig.pages) == true)
            default: Issue.record("title bar \(isTitleBar): \(press)"); continue
            }
            let now = rig.window.convertPoint(toScreen: event.locationInWindow)
            #expect(abs(now.x - onScreen.x) < 0.01 && abs(now.y - onScreen.y) < 0.01 && presses.made.isEmpty, "\(now) \(onScreen)")
        }
    }

    /// Reduce Motion, and turned round after a moment for a film without a still that is slow to come: the camera is there at once, and the
    /// ground still goes all the way to black.
    @Test func theGroundIsDarkAlthoughTheCameraWasThereFirst() throws {
        let rig = FlightRig()
        rig.reduces = true
        rig.play()
        #expect(rig.camera.leave(still: RoomStageTests.bitmap(320, 180)))
        rig.pass(0.05)
        rig.firstFrame = false
        rig.camera.enter(RoomCue(aspect: 16.0 / 9))
        let veils = try #require(rig.way).moments.map { $0.pose?.veil ?? 0 }
        #expect((veils.last ?? 0) > 0.99 && zip(veils, veils.dropFirst()).allSatisfy { abs($0 - $1) < 0.08 }, "\(veils.last ?? 0)")
        rig.run(1)
        #expect(!rig.camera.isRunning && rig.view.whole == 1 && rig.camera.flight.trajectory == nil)
    }

    // MARK: The ground's own changes

    private static func ground(_ hue: CGFloat, head: CGFloat = 0) throws -> RoomGround {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        return RoomGround(soft: image, clear: image, ink: RoomInk(hue: hue, saturation: 0.5, dark: true),
                          geometry: RoomGeometry(size: CGSize(width: 1180, height: 760), contentX: 216), kind: .still, head: head)
    }

    /// The shade a bright film needs at the head of a list comes with the film, not at once.
    @Test func theShadeAtTheHeadOfAListComesWithItsFilm() throws {
        let rig = FlightRig(), stage = rig.ui.stage
        stage.setFocus(.list)
        rig.now += 2
        rig.camera.step(2)
        stage.onGround?(try Self.ground(0.1), true)
        #expect(rig.view.headOpacity == 0)
        stage.onGround?(try Self.ground(0.2, head: 0.6), true)
        let shade = try #require(rig.view.turnedHead)
        #expect(shade.first == 0 && abs((shade.last ?? 0) - 0.6) < 1e-6 && zip(shade, shade.dropFirst()).allSatisfy { $0 <= $1 && $1 - $0 < 0.02 }, "\(shade)")
        rig.now += 1
        rig.camera.step(1)
        #expect(!rig.view.isTurning && rig.view.turnedHead == nil && abs(rig.view.headOpacity - 0.6) < 1e-6, "\(rig.view.headOpacity)")
    }

    /// The next film comes in as one movement that is handed over whole: a busy main thread changes nothing about it.
    @Test func theNextGroundComesInWhileThePagesAreBusy() throws {
        let rig = FlightRig(), stage = rig.ui.stage
        for hue in [0.1, 0.2] { stage.onGround?(try Self.ground(hue), true) }
        let turn = try #require(rig.view.turned)
        #expect(rig.view.isTurning && rig.camera.isRunning && !rig.camera.flight.isShaped && rig.way == nil)
        #expect(turn.begins == rig.now && abs(turn.length - 0.80) < 1e-6 && turn.over.count == 97, "\(turn.length) \(turn.over.count)")
        #expect(turn.over.first == 0 && turn.over.last == 1 && zip(turn.over, turn.over.dropFirst()).allSatisfy { $0 <= $1 })
        for (n, value) in turn.over.enumerated() { #expect(abs(value - Float(RoomCurve.smooth(Double(n) / 120 / 0.80))) < 1e-4) }
        usleep(100_000)
        #expect(try #require(rig.view.turned).over == turn.over)
        // The page asks for a wide shade when half of it is past: the film goes on where it was, and the glass has its colour.
        rig.now += 0.5
        stage.setFocus(.list)
        let next = try #require(rig.view.turned)
        #expect(abs(next.over[0] - Float(RoomCurve.smooth(0.5 / 0.80))) < 1e-4 && abs(next.length - 0.5) < 1e-6 && next.over.last == 1)
        #expect(next.list.first == 0 && next.list.last == 1 && abs(stage.ink.hue - 0.2) < 1e-6)
        // Back again on the way: from where it is.
        rig.now += 0.2
        stage.setFocus(.clear)
        let back = try #require(rig.view.turned)
        #expect(abs(back.list[0] - Float(RoomCurve.smooth(0.4))) < 1e-4 && back.list.last == 0, "\(back.list[0])")
        rig.now += 1
        stage.setFocus(.soft)
        let soft = try #require(rig.view.turned)
        #expect(soft.clear.first == 1 && soft.clear.last == 0 && soft.over.allSatisfy { $0 == 0 } && rig.view.opacities.list == 0, "\(rig.view.opacities)")
        rig.now += 1
        rig.camera.step(0.6)
        #expect(!rig.view.isTurning && rig.view.turned == nil && rig.view.opacities.clear == 0 && !rig.camera.isRunning)
    }

    /// Nobody steps it: the clock changes the colour half way, puts the film that waited on after it, and clears up.
    @Test(.timeLimit(.minutes(1))) func theGroundChangesWithoutASingleFrame() async throws {
        let rig = FlightRig(), stage = rig.ui.stage
        rig.camera.clock = { CACurrentMediaTime() }
        rig.reduces = true
        for hue in [0.1, 0.2, 0.3] { stage.onGround?(try Self.ground(hue), true) }
        #expect(abs(stage.ink.hue - 0.1) < 1e-6 && rig.view.mix.waiting != nil)
        for _ in 0..<200 where rig.view.isTurning { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!rig.view.isTurning && rig.view.turned == nil && !rig.view.isAnimating && abs(stage.ink.hue - 0.3) < 1e-6 && rig.view.opacities.over == 0)
    }

    /// The change goes on over the way into a film, and neither takes the other's movement away.
    @Test func theGroundChangesOnTheWay() throws {
        let rig = FlightRig(), stage = rig.ui.stage
        for hue in [0.1, 0.2] { stage.onGround?(try Self.ground(hue), true) }
        rig.camera.enter(RoomCue(aspect: 16.0 / 9)); rig.opened(16.0 / 9)
        #expect(rig.view.isFlying && rig.view.turned != nil)
        rig.now += 0.3
        stage.setFocus(.soft)
        #expect(rig.view.isFlying && abs((rig.view.turned?.over.first ?? 0) - Float(RoomCurve.smooth(0.3 / 0.80))) < 1e-4)
        rig.run(2)
        #expect(!rig.view.isTurning && rig.view.turned == nil && rig.traces.isEmpty && rig.ui.roomMove == nil, "\(rig.traces)")
    }
}
