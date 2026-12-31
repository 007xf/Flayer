import SwiftUI

// The launch moment: the window comes up with the last film's ground out of focus; the ribbon of the mark is drawn from the tip of its
// flame, the word follows, and both fly to their place at the top left while the still gets sharp and the page comes up. It runs purely
// in the view layer, after the window is shown and the launch items are handed over, so it can never delay showing the window or opening
// a file. This file has the decision and the timeline; what is drawn is in `FlayerLaunchLayer.swift`.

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

    /// Seconds.
    static let totalDuration = 1.3
    /// From here on the ground is let go of its blur (`RoomStage` changes the focus in its own time).
    static let focusAt = 0.50
    /// The mark is this much larger in the middle of the window than in the sidebar.
    static let startScale: CGFloat = 3.5

    /// What is on screen at one instant of the moment: every part from 0 (not begun) to 1 (at rest).
    struct Frame: Equatable {
        /// How much of the ribbon is drawn.
        var draw: Double
        /// The word: its opacity, and the last of its way to the right.
        var word: Double
        /// The way from the middle of the window to the place at the top left; the size follows it.
        var fly: Double
        /// The ground from out of focus to sharp (offscreen pictures only: the window has the ground do it).
        var sharp: Double
        var sidebar: Double
        /// The page beside the sidebar and its top row.
        var content: Double

        /// The size of the mark and the word, in units of their size in the sidebar.
        func scale(landing: CGFloat = 1) -> CGFloat { landing + (FlayerLaunchMoment.startScale - landing) * (1 - fly) }

        static let start = Frame(draw: 0, word: 0, fly: 0, sharp: 0, sidebar: 0, content: 0)
        static let end = Frame(draw: 1, word: 1, fly: 1, sharp: 1, sidebar: 1, content: 1)
    }

    /// The frame at `seconds` after the moment starts, in the window as in the offscreen snapshot.
    static func frame(at t: Double) -> Frame {
        Frame(draw: ramp(t, 0.02, 0.52), word: out(t, 0.34, 0.34), fly: ramp(t, 0.62, 0.46), sharp: ramp(t, focusAt, 0.62),
              sidebar: out(t, 0.78, 0.40), content: out(t, 0.86, 0.42))
    }

    /// The frame at a fraction of the whole moment (the snapshot's `--launch-progress`).
    static func frame(atProgress progress: Double) -> Frame { frame(at: min(max(progress, 0), 1) * totalDuration) }

    /// Slow at both ends.
    static func ramp(_ t: Double, _ start: Double, _ duration: Double) -> Double {
        let x = min(max((t - start) / duration, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// Fast at first, then coming to rest.
    static func out(_ t: Double, _ start: Double, _ duration: Double) -> Double {
        1 - pow(1 - min(max((t - start) / duration, 0), 1), 3)
    }
}

/// Process-wide facts the decision needs. The app shell fills them in before it creates the window.
@MainActor
enum FlayerLaunchState {
    static var launchCarriesItems = false
    static var windowReopened = false
    private static var decided = false

    /// Makes the decision for the first home screen of the process. Whatever it is, later screens skip, and do not even ask `hasMedia`: the
    /// screen that asks follows it, so the next film that starts would evaluate the whole page.
    static func takeDecision(hasMedia: @autoclosure () -> Bool) -> FlayerLaunchMoment.Decision {
        let decision = FlayerLaunchMoment.decide(.init(alreadyDecided: decided, launchCarriesItems: launchCarriesItems, hasMedia: !decided && hasMedia(),
                                                       isReopen: windowReopened, reduceMotion: FlayerAccessibility.reduceMotion,
                                                       isAutomation: FlayerUITestEnvironment.requested && !FlayerUITestOptions.current.playsLaunch))
        decided = true
        return decision
    }
}
