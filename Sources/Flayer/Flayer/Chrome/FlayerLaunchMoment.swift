import SwiftUI

// The launch moment: on the home screen only, the brand mark fades and scales in (0.96 to 1) and the wordmark rises, then the
// home content fades in. Only when the mark's artwork cannot be loaded is the vector mark stroked on instead. It runs purely in
// the view layer, after the window is shown and the launch items are handed over, so it can never delay showing the window or
// opening a file.

/// The rounded play triangle of the app icon, drawn as a shape (the outline of the mock-up's `i-mark` symbol).
struct FlayerBrandMark: Shape {
    /// The symbol's view box.
    private static let box: CGFloat = 32

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / Self.box
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        var path = Path()
        path.move(to: point(11, 6.5))
        path.addCurve(to: point(14, 4.8), control1: point(11, 4.9), control2: point(12.7, 4))
        path.addLine(to: point(27, 14.3))
        path.addCurve(to: point(27, 17.7), control1: point(28.1, 15.1), control2: point(28.1, 16.9))
        path.addLine(to: point(14, 27.2))
        path.addCurve(to: point(11, 25.5), control1: point(12.7, 28), control2: point(11, 27.1))
        path.closeSubpath()
        return path
    }
}

enum FlayerLaunchMoment {
    // MARK: Decision

    /// What the decision depends on. Every field is a plain value so the rule is a pure function.
    struct Context: Equatable {
        /// The moment already ran, or was already ruled out, in this process.
        var alreadyDecided = false
        /// The launch brought files, a playlist, URLs, a dialog request or a file to reopen.
        var launchCarriesItems = false
        /// Media is loaded (the home screen is not what the user is about to see).
        var hasMedia = false
        /// The window was brought back after the launch (Dock click, a second open request).
        var isReopen = false
        var reduceMotion = false
        /// An isolated GUI-test run: the home screen must be there at once.
        var isAutomation = false
    }

    enum SkipReason: Equatable {
        case alreadyDecided, carriesItems, mediaLoaded, reopen, reduceMotion, automation
    }

    enum Decision: Equatable {
        case play
        case skip(SkipReason)

        var plays: Bool { self == .play }
    }

    /// The moment plays once per process, on a plain launch with nothing to open. Reduce Motion skips it: the home
    /// screen then shows at once, with the brand mark still in the sidebar.
    static func decide(_ context: Context) -> Decision {
        if context.isAutomation { return .skip(.automation) }
        if context.alreadyDecided { return .skip(.alreadyDecided) }
        if context.isReopen { return .skip(.reopen) }
        if context.hasMedia { return .skip(.mediaLoaded) }
        if context.launchCarriesItems { return .skip(.carriesItems) }
        if context.reduceMotion { return .skip(.reduceMotion) }
        return .play
    }

    /// Whether the launch brings something to open or show, in which case the home screen is not the destination.
    static func launchCarriesItems(options: LaunchOptions, pendingURLs: [URL], reopensLastFile: Bool) -> Bool {
        !options.files.isEmpty || !options.playlistFiles.isEmpty || !options.directItems.isEmpty || !options.handoffItems.isEmpty || !pendingURLs.isEmpty
            || options.autoplayRequested || options.fromClipboard || options.showFileDialog || options.showURLDialog || options.showFolderDialog
            || reopensLastFile
    }

    // MARK: Timeline

    /// Seconds. The mark settles in over `drawDuration`; the wordmark rises while it does; the cover fades
    /// away over `settleDuration`, which is when the home content appears.
    static let drawDuration = FlayerMotion.launchDraw.seconds
    static let wordmarkStart = 0.45
    static let wordmarkDuration = 0.5
    static let holdUntil = 1.1
    static let settleDuration = FlayerMotion.launchSettle.seconds
    static let totalDuration = holdUntil + settleDuration

    /// What is on screen at one instant of the moment.
    struct Frame: Equatable {
        /// How far the mark has come in, 0...1: its opacity, and its scale from 0.96 to 1. The vector fallback draws this
        /// fraction of its outline instead.
        var mark: Double
        /// Wordmark rise and opacity, 0...1.
        var wordmark: Double
        /// Opacity of the cover that hides the home content.
        var cover: Double

        /// Opacity of the home content under the cover.
        var content: Double { 1 - cover }

        static let start = Frame(mark: 0, wordmark: 0, cover: 1)
        static let end = Frame(mark: 1, wordmark: 1, cover: 0)
    }

    /// The frame at `seconds` after the moment starts. Used by the offscreen snapshot, which cannot run the
    /// animation; the live moment animates the same three values with the `FlayerMotion` curves.
    static func frame(at seconds: Double) -> Frame {
        func eased(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return 1 - pow(1 - t, 3)
        }
        func smooth(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return t * t * (3 - 2 * t)
        }
        return Frame(mark: eased(seconds / drawDuration),
                     wordmark: eased((seconds - wordmarkStart) / wordmarkDuration),
                     cover: 1 - smooth((seconds - holdUntil) / settleDuration))
    }

    /// The frame at a fraction of the whole moment (the snapshot's `--launch-progress`).
    static func frame(atProgress progress: Double) -> Frame {
        frame(at: min(max(progress, 0), 1) * totalDuration)
    }
}

/// Process-wide facts the decision needs. The app shell fills them in before it creates the window.
@MainActor
enum FlayerLaunchState {
    static var launchCarriesItems = false
    static var windowReopened = false
    private static var decided = false

    /// Makes the decision for the first home screen of the process. Whatever it is, later screens skip.
    static func takeDecision(hasMedia: Bool) -> FlayerLaunchMoment.Decision {
        let decision = FlayerLaunchMoment.decide(.init(alreadyDecided: decided, launchCarriesItems: launchCarriesItems, hasMedia: hasMedia,
                                                       isReopen: windowReopened, reduceMotion: FlayerAccessibility.reduceMotion,
                                                       isAutomation: FlayerUITestEnvironment.requested))
        decided = true
        return decision
    }
}

/// The cover drawn over the home screen while the moment plays.
struct FlayerLaunchCover: View {
    let frame: FlayerLaunchMoment.Frame

    var body: some View {
        ZStack {
            Rectangle().fill(FlayerPalette.Surface.background)
            VStack(spacing: FlayerSpace.xl) {
                mark
                FlayerWordmark(cut: .large, capHeight: FlayerWordmark.capHeight(typeSize: FlayerMetrics.launchWordmarkType, cut: .large))
                    .opacity(frame.wordmark)
                    .offset(y: (1 - frame.wordmark) * FlayerSpace.lg)
            }
        }
        .opacity(frame.cover)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The owner's artwork fading and scaling in; the vector mark is stroked on only when the artwork cannot be loaded.
    @ViewBuilder private var mark: some View {
        if FlayerBrandImageStore.shared.isAvailable(.full) {
            FlayerBrandImage(size: FlayerMetrics.launchMark)
                .opacity(frame.mark)
                .scaleEffect(FlayerMetrics.launchMarkStartScale + (1 - FlayerMetrics.launchMarkStartScale) * frame.mark)
        } else {
            FlayerBrandMark()
                .trim(from: 0, to: frame.mark)
                .stroke(FlayerPalette.flameGradient,
                        style: StrokeStyle(lineWidth: FlayerMetrics.launchMark * 0.05, lineCap: .round, lineJoin: .round))
                .frame(width: FlayerMetrics.launchMark, height: FlayerMetrics.launchMark)
        }
    }
}
