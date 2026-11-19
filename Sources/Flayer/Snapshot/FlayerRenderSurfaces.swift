import AppKit
import SwiftUI

/// The registry of photographable surfaces. Each entry builds its view with fixture state; the groups live in
/// extensions (`FlayerRenderSurfaces+Main`, `+Inspector`, `+Dialogs`, `+Windows`).
@MainActor
enum FlayerRenderSurfaces {
    static let all: [FlayerRenderSurface] = main + home + inspector + dialogs + windows + online + design + overWhite + aiModels + aiTranslator + transcription + audioEffects

    /// The main window: the video (or the fixture frame) at the bottom, the real chrome view on top.
    static func mainStage(_ env: FlayerRenderEnv, _ state: FlayerRenderFixture.State, recents: Bool = false, expandedControls: Bool = false, launchProgress: Double? = nil, countdownNow: Date? = nil,
                          configure: (FlayerSession) -> Void = { _ in }) -> FlayerRenderBuilt {
        env.fixture.apply(state)
        env.fixture.showRecents(recents)
        configure(env.session)
        if !env.session.hasMedia {
            // The home screen is photographed with its titles, their posters and the notice settled: the model is built and every poster seeded first.
            FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = true
            FlayerRenderHome.prepare(env.session)
        }
        let root = FlayerCanvasView(frame: NSRect(origin: .zero, size: env.size))
        root.showsMedia = env.session.hasMedia
        pin(videoLayer(env), in: root)
        let session = env.session
        let chrome = env.host(PlayerChromeView(session: session)
            .environment(\.flayerKeyboardFocus, session.ui.keyboardFocus)
            .environment(\.flayerCountdownNow, countdownNow)
            .flayerTextScaleRoot(), expandedControls: expandedControls, launchProgress: launchProgress)
        pin(chrome, in: root)
        var built = FlayerRenderBuilt(view: root)
        let showsMedia = env.session.hasMedia
        built.configureWindow = { FlayerWindowController.configureWindow($0, showsMedia: showsMedia) }
        built.notes.append(env.frame != nil ? "A generated frame stands in for the video." : "An opaque black view stands in for the video view, as in the real window.")
        return built
    }

    /// What the real window stacks directly above its canvas: the engine's video view. A generated frame when the
    /// surface is photographed over video, otherwise the opaque black view the engine leaves there without a picture.
    static func videoLayer(_ env: FlayerRenderEnv) -> NSView {
        if let frame = env.frame { return FlayerRenderFrameView(frame: frame) }
        return FlayerRenderVideoStandIn()
    }

    static func pin(_ view: NSView, in parent: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor), view.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            view.topAnchor.constraint(equalTo: parent.topAnchor), view.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }
}
