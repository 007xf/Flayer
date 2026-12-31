import AppKit
import SwiftUI

// What the launch moment draws. The page is there from the first frame and is evaluated once: what changes with every frame is read by
// the few small views and modifiers of this file.

// MARK: - The run

/// One launch moment on its way. The page holds it and does not observe it.
@MainActor
final class FlayerLaunchRun: ObservableObject {
    enum Phase: Equatable {
        case running
        /// A film was opened meanwhile: nothing of the launch is drawn any more, and the page stays as dim as it was, for the camera
        /// takes it away from there.
        case yielded
        case done
    }

    /// What the views draw: the run as it is, or the instant an offscreen picture was asked for.
    struct Look: Equatable {
        var frame: FlayerLaunchMoment.Frame
        /// The mark and the word on their way.
        var showsLayer: Bool
        /// The mark and the word of the sidebar.
        var showsLanded: Bool
    }

    /// The coordinate space of the page, in which the landing place is measured.
    static let space = "flayerLaunch"

    @Published private(set) var phase: Phase
    @Published private(set) var seconds: Double
    /// Where the sidebar has its mark and word; nil until it was laid out.
    @Published private(set) var landing: CGRect?
    /// Off in a test, which calls `step` itself.
    let drivesItself: Bool

    private var ticks = 0
    private var watchdog: Task<Void, Never>?
    private weak var stage: RoomStage?
    /// The moment lies over the page as a list or a dialog does (`RoomStage.setCovered`).
    private let groundID = UUID()
    private var holdsFocus: Bool

    init(plays: Bool, drivesItself: Bool = true) {
        phase = plays ? .running : .done
        seconds = plays ? 0 : FlayerLaunchMoment.totalDuration
        holdsFocus = plays
        self.drivesItself = drivesItself
    }

    func look(frozen progress: Double?) -> Look {
        if let progress { return Look(frame: FlayerLaunchMoment.frame(atProgress: progress), showsLayer: progress < 1, showsLanded: progress >= 1) }
        let frame = phase == .done ? .end : FlayerLaunchMoment.frame(at: seconds)
        // Where the mark had landed already it stays; a mark still on its way is gone.
        return Look(frame: frame, showsLayer: phase == .running, showsLanded: phase != .running && frame.fly >= 1)
    }

    func step(_ dt: Double) {
        guard phase == .running else { return }
        ticks &+= 1
        let next = seconds + dt
        if next >= FlayerLaunchMoment.focusAt { releaseFocus() }
        if next >= FlayerLaunchMoment.totalDuration { finish() } else { seconds = next }
    }

    /// To the end state at once.
    func finish() {
        guard phase != .done else { return }
        stop()
        phase = .done
    }

    /// A film takes the window.
    func yield() {
        guard phase == .running else { return }
        stop()
        phase = .yielded
    }

    private func stop() {
        watchdog?.cancel(); watchdog = nil
        releaseFocus()
    }

    func landed(at frame: CGRect) { if landing != frame { landing = frame } }

    // MARK: The ground

    /// Until its turn comes the ground is out of focus, whatever the pages say; the stage remembers what they said last.
    func holdGround(of stage: RoomStage) {
        guard holdsFocus else { return }
        self.stage = stage
        stage.setCovered(groundID, true)
    }

    private func releaseFocus() {
        holdsFocus = false
        stage?.setCovered(groundID, false)
        stage = nil
    }

    // MARK: The clock

    /// The system calls nobody for a window that cannot be seen: a run that gets no frames is brought to its end.
    func guardAgainstStandstill(after limit: Duration = .seconds(1)) {
        guard phase == .running, watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                guard let seen = self?.ticks else { return }
                try? await Task.sleep(for: limit)
                // The main thread itself may have been busy all the time: then the frame that waited comes first.
                if !Task.isCancelled, self?.ticks == seen { try? await Task.sleep(for: .milliseconds(40)) }
                guard !Task.isCancelled, let self, self.phase == .running else { return }
                if self.ticks == seen { return self.finish() }
            }
        }
    }
}

private struct FlayerLaunchKey: EnvironmentKey {
    static let defaultValue: FlayerLaunchRun? = nil
}

extension EnvironmentValues {
    /// The launch moment whose mark lands in this sidebar; nil in every other one (the drawer).
    var flayerLaunch: FlayerLaunchRun? {
        get { self[FlayerLaunchKey.self] }
        set { self[FlayerLaunchKey.self] = newValue }
    }
}

// MARK: - The page under it

/// Brings a part of the page up. It takes clicks as soon as there is something of it to see.
struct FlayerLaunchReveal: ViewModifier {
    enum Part { case sidebar, content }
    @ObservedObject var run: FlayerLaunchRun
    let part: Part
    static let visible = 0.05
    @Environment(\.flayerSnapshot) private var snapshot

    func body(content: Content) -> some View {
        let frame = run.look(frozen: snapshot?.launchProgress).frame
        let light = part == .sidebar ? frame.sidebar : frame.content
        content.opacity(light).allowsHitTesting(light > Self.visible)
    }
}

/// The page comes up a little from below; the top row over it does not.
struct FlayerLaunchRise: ViewModifier {
    @ObservedObject var run: FlayerLaunchRun
    @Environment(\.flayerSnapshot) private var snapshot
    static let distance: CGFloat = 14

    func body(content: Content) -> some View {
        content.offset(y: Self.distance * (1 - run.look(frozen: snapshot?.launchProgress).frame.content))
    }
}

private struct FlayerLaunchLanding: ViewModifier {
    @ObservedObject var run: FlayerLaunchRun
    @Environment(\.flayerSnapshot) private var snapshot

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(FlayerLaunchRun.space)) } action: { run.landed(at: $0) }
            .opacity(run.look(frozen: snapshot?.launchProgress).showsLanded ? 1 : 0)
    }
}

private struct FlayerLaunchLandingPlace: ViewModifier {
    @Environment(\.flayerLaunch) private var run

    @ViewBuilder func body(content: Content) -> some View {
        if let run { content.modifier(FlayerLaunchLanding(run: run)) } else { content }
    }
}

extension View {
    /// The place where the flying mark and word come to rest. They are hidden here until then.
    func flayerLaunchLanding() -> some View { modifier(FlayerLaunchLandingPlace()) }
}

// MARK: - The mark and the word

/// The mark and the word beside it, as in the sidebar (`scale` 1, everything drawn) or on their way there.
struct FlayerBrandLockup: View {
    var scale: CGFloat = 1
    var draw = 1.0
    var word = 1.0

    static func size(scale: CGFloat) -> CGSize {
        let word = Self.word(scale: scale)
        return CGSize(width: (FlayerMetrics.sidebarBrandMark + FlayerMetrics.sidebarBrandGap) * scale + word.boxWidth, height: FlayerMetrics.sidebarBrandMark * scale)
    }

    private static func word(scale: CGFloat) -> FlayerWordmark {
        FlayerWordmark(cut: .small, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.sidebarWordmarkType * scale, cut: .small), isPlain: true)
    }

    var body: some View {
        HStack(spacing: FlayerMetrics.sidebarBrandGap * scale) {
            if scale == 1, draw >= 1 { FlayerBrandImage(size: FlayerMetrics.sidebarBrandMark) } else { FlayerLaunchMark(scale: scale, draw: draw) }
            Self.word(scale: scale).opacity(word).offset(x: (1 - word) * -8 * scale)
        }
        .frame(height: FlayerMetrics.sidebarBrandMark * scale)
    }
}

/// The mark while it is drawn and while it flies: one rendition for every size, so that no frame has a picture to make.
private struct FlayerLaunchMark: View {
    let scale: CGFloat
    let draw: Double
    @Environment(\.displayScale) private var displayScale

    private static let glow = Color(red: 1, green: 0.45, blue: 0.2)

    var body: some View {
        let size = FlayerMetrics.sidebarBrandMark * scale
        let points = FlayerMetrics.sidebarBrandMark * FlayerLaunchMoment.startScale
        Group {
            if let image = FlayerBrandImageStore.shared.rendition(.full, pixels: Int((points * max(displayScale, 1)).rounded(.up))) {
                Image(decorative: image, scale: CGFloat(image.width) / size).resizable().interpolation(.high)
                    .mask {
                        if draw >= 1 { Rectangle() } else {
                            FlayerRibbonPath().trim(from: 0, to: draw)
                                .stroke(.white, style: StrokeStyle(lineWidth: 12.5 * scale, lineCap: .round, lineJoin: .round))
                                .blur(radius: 1.2 * scale)
                        }
                    }
            } else {
                FlayerBrandMark().fill(FlayerPalette.flameGradient).opacity(draw)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Self.glow.opacity(0.45 * min(1, max(0, Double(scale) - 1))), radius: 16 * scale / 3)
    }
}

/// The way of the ribbon through the mark, from the tip of the flame round to where it closes. In the units of the 1024 px artwork.
private struct FlayerRibbonPath: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 1024
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit) }
        var path = Path()
        path.move(to: point(330, 20))
        path.addQuadCurve(to: point(250, 240), control: point(200, 110))
        path.addLine(to: point(800, 560))
        path.addLine(to: point(255, 880))
        path.addLine(to: point(250, 200))
        return path
    }
}

// MARK: - The layer

/// Lies over the page while the moment runs: the mark and the word on their way, the clock, and an eye on what must not wait for them.
struct FlayerLaunchLayer: View {
    @ObservedObject var run: FlayerLaunchRun
    let session: FlayerSession
    let size: CGSize
    let sidebarVisible: Bool
    @Environment(\.flayerSnapshot) private var snapshot

    /// Where the mark and the word stand at an instant.
    struct Pose: Equatable {
        var scale: CGFloat
        /// The upper left corner.
        var origin: CGPoint
        var word: Double
        var opacity: Double

        /// Into the sidebar both fly to `landing`. Without a sidebar there is only the round button at the top left: the mark flies to the
        /// mark in it, the word goes out on the way, and once there the mark leaves its place to the button's, which has come up under it.
        /// That is a cross-fade and not the same picture: at its size the button has the simplified cut. The two marks stand in one place.
        static func at(_ frame: FlayerLaunchMoment.Frame, seconds: Double, size: CGSize, landing: CGRect?) -> Pose {
            let target = landing ?? button
            let scale = frame.scale(landing: landing == nil ? button.width / FlayerMetrics.sidebarBrandMark : 1)
            let start = FlayerBrandLockup.size(scale: FlayerLaunchMoment.startScale)
            let x = (size.width - start.width) / 2, y = size.height / 2
            // The very numbers of the place once it is reached, not what a sum makes of them.
            guard frame.fly < 1 else {
                return Pose(scale: scale, origin: target.origin, word: landing == nil ? 0 : frame.word,
                            opacity: landing == nil ? 1 - FlayerLaunchMoment.ramp(seconds, 1.08, 0.20) : 1)
            }
            return Pose(scale: scale, origin: CGPoint(x: x + (target.minX - x) * frame.fly,
                                                      y: y + (target.midY - y) * frame.fly - FlayerMetrics.sidebarBrandMark * scale / 2),
                        word: landing == nil ? frame.word * (1 - frame.fly) : frame.word, opacity: 1)
        }

        /// The mark in the top row's button (`HomeTopRow`), which stands at the same place on every page.
        static let button: CGRect = {
            let inset = (FlayerMetrics.homeCompactButton - RoomMetrics.drawerMark) / 2
            return CGRect(x: FlayerMetrics.trafficLightClearance + inset, y: RoomMetrics.topBarTop + inset, width: RoomMetrics.drawerMark, height: RoomMetrics.drawerMark)
        }()

        /// The sidebar's place before it was laid out.
        static let sidebar = CGRect(origin: CGPoint(x: RoomMetrics.sidebarInset + FlayerSpace.sm, y: FlayerMetrics.homeSidebarTopInset), size: FlayerBrandLockup.size(scale: 1))
    }

    var body: some View {
        let frozen = snapshot?.launchProgress
        let look = run.look(frozen: frozen)
        ZStack(alignment: .topLeading) {
            Color.clear
            if look.showsLayer {
                let seconds = frozen.map { $0 * FlayerLaunchMoment.totalDuration } ?? run.seconds
                let pose = Pose.at(look.frame, seconds: seconds, size: size, landing: sidebarVisible ? run.landing ?? Pose.sidebar : nil)
                FlayerBrandLockup(scale: pose.scale, draw: look.frame.draw, word: pose.word)
                    .fixedSize()
                    .offset(x: pose.origin.x, y: pose.origin.y)
                    .opacity(pose.opacity)
                    // Gone at once, also where the page comes up in a fade.
                    .transition(.identity)
            }
            if frozen == nil, run.phase != .done {
                FlayerLaunchWatch(run: run, session: session)
                if run.drivesItself { FlayerLaunchClock(run: run) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Nothing waits for the moment: a film sends it away, and whatever else the user turns to finds the page at rest.
private struct FlayerLaunchWatch: View {
    let run: FlayerLaunchRun
    let session: FlayerSession
    @Environment(\.roomStage) private var stage

    private var ui: FlayerUIState { session.ui }

    var body: some View {
        Color.clear
            .onAppear { if let stage { run.holdGround(of: stage) } }
            // The page went (a window that closes): nobody else would let go of the ground.
            .onDisappear { run.finish() }
            .onChange(of: ui.roomMove) { _, move in if move == .entering { run.yield() } else { comeUp() } }
            // The mark would lie over the line that says what a drop does.
            .onChange(of: ui.dropTargeted) { if ui.dropTargeted { comeUp() } }
            // A film without the camera (a window nobody sees, a hand-over).
            .onChange(of: session.hasMedia) { if ui.roomMove == nil { run.finish() } }
            .onChange(of: ui.overlay) { run.finish() }
            .onChange(of: ui.roomCover.isCovered) { run.finish() }
            .onChange(of: ui.navigation.route) { run.finish() }
    }

    /// The film was not opened, or left at once, and the camera has hardly moved; or something is dragged over the window. The page is as
    /// dim as the moment left it: it comes up in a short fade, however far the camera had come, and not from one frame to the next.
    private func comeUp() {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: false)) { run.finish() }
    }
}

/// The display's own clock, from the first frame the window shows.
private struct FlayerLaunchClock: NSViewRepresentable {
    let run: FlayerLaunchRun

    func makeNSView(context: Context) -> ClockView { ClockView(run: run) }
    func updateNSView(_ view: ClockView, context: Context) {}
    static func dismantleNSView(_ view: ClockView, coordinator: ()) { view.stop() }

    final class ClockView: NSView {
        private let run: FlayerLaunchRun
        private var link: CADisplayLink?
        private var last: Double?

        init(run: FlayerLaunchRun) {
            self.run = run
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let content = window?.contentView, run.phase == .running else { return }
            let link = content.displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
            run.guardAgainstStandstill()
        }

        func stop() { link?.invalidate(); link = nil; last = nil }

        @objc private func tick(_ link: CADisplayLink) {
            guard run.phase == .running else { return stop() }
            let dt = RoomCamera.elapsed(to: link.targetTimestamp, since: last, frame: link.duration)
            last = link.targetTimestamp
            run.step(dt)
        }
    }
}

/// Offscreen pictures have no window whose ground gets sharp by itself: the soft ground lies over the sharp one as far as it still would.
struct FlayerLaunchFrozenGround: View {
    let progress: Double
    @Environment(\.roomStage) private var stage

    var body: some View {
        if let ground = stage?.ground {
            Image(decorative: ground.soft, scale: 1).resizable().interpolation(.high)
                .opacity(1 - FlayerLaunchMoment.frame(atProgress: progress).sharp)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
