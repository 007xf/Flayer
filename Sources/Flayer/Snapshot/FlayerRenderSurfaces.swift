import AppKit
import SwiftUI

/// The registry of photographable surfaces. Each entry builds its view with fixture state; the groups live in
/// extensions (`FlayerRenderSurfaces+Main`, `+Inspector`, `+Dialogs`, `+Windows`).
@MainActor
enum FlayerRenderSurfaces {
    static let all: [FlayerRenderSurface] = [
        main, home, detail, detailUnits, inspector, dialogs, windows, online, design, overWhite, aiModels, aiTranslator, transcription,
        audioEffects, player073Controls, linkUpdate, handoff, drives, menuBar, vod, vodSources,
        shell, shellHome, vodSettings, vodFollow, vodDetail070, vod073, vodPlayer, vodInspector, cinema, libraryTools, localTools,
        settings073, live,
    ].flatMap { $0 }

    /// The main window: the video (or the fixture frame) at the bottom, the real chrome view on top.
    static func mainStage(_ env: FlayerRenderEnv, _ state: FlayerRenderFixture.State, recents: Bool = false, expandedControls: Bool = false, launchProgress: Double? = nil, countdownNow: Date? = nil, scrubPreview: FlayerScrubberPreviewOverride? = nil, filmShape: CGFloat? = nil,
                          configure: (FlayerSession) -> Void = { _ in }) -> FlayerRenderBuilt {
        env.fixture.apply(state)
        env.fixture.showRecents(recents)
        prepareGround(env.session, env)
        configure(env.session)
        // A list closed since the last surface has started the time after which the controls hide: a picture is not to depend on it.
        env.session.ui.isPlaying = { false }
        if !env.session.hasMedia {
            // The home screen is photographed with its titles, their posters and the notice settled: the model is built and every poster seeded first.
            FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = true
            FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
            FlayerRenderHome.prepare(env.session)
        }
        let root = FlayerCanvasView(frame: NSRect(origin: .zero, size: env.size))
        root.showsMedia = env.session.hasMedia
        // With a shape the picture keeps it and black shows above and below, as in full screen.
        pin(videoLayer(env), in: root, topAndBottom: filmShape.map { max((env.size.height - env.size.width / $0) / 2, 0) } ?? 0)
        if filmShape != nil { root.wantsLayer = true; root.layer?.backgroundColor = NSColor.black.cgColor }
        let session = env.session
        let chrome = env.host(PlayerChromeView(session: session)
            .environment(\.flayerKeyboardFocus, session.ui.keyboardFocus)
            .environment(\.flayerCountdownNow, countdownNow)
            .environment(\.flayerScrubberPreview, scrubPreview)
            .flayerTextScaleRoot(), expandedControls: expandedControls, launchProgress: launchProgress)
        pin(chrome, in: root)
        var built = FlayerRenderBuilt(view: root)
        let showsMedia = env.session.hasMedia
        built.configureWindow = { FlayerWindowController.configureWindow($0, showsMedia: showsMedia) }
        built.notes.append(env.frame != nil ? "A generated frame stands in for the video." : "An opaque black view stands in for the video view, as in the real window.")
        return built
    }

    /// A generated 16:9 gradient picture for the seek-bar preview card (no play mark, so it reads as a video frame).
    static func scrubPreviewImage() -> CGImage? {
        let image = FlayerRenderImages.poster(seed: 3, size: NSSize(width: 344, height: 194), playMark: false)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// A player surface with the pointer parked on the seek bar at `fraction`; the picture is generated, no thumbnail is requested.
    static func scrubHover(_ env: FlayerRenderEnv, fraction: Double, picture: Bool, mini: Bool = false) -> FlayerRenderBuilt {
        var built = mainStage(env, .playing, scrubPreview: FlayerScrubberPreviewOverride(fraction: fraction, image: picture ? scrubPreviewImage() : nil)) {
            if mini { $0.ui.isMiniMode = true }
        }
        built.notes.append("The pointer is parked on the seek bar at \(Int(fraction * 100)) %; the picture is a generated gradient and no thumbnail is requested.")
        return built
    }

    /// Network video with on-disk cached ranges merged onto the timeline (spec 5.3 & 7) and a seeded hover state.
    static func networkScrubHover(_ env: FlayerRenderEnv, fraction: Double, picture: Bool) -> FlayerRenderBuilt {
        let generation: UInt64 = 42
        let totalBytes: Int64 = 1_000_000_000
        let cachedRanges: [Range<Int64>] = [0..<320_000_000, 520_000_000..<720_000_000]
        var built = mainStage(env, .playing, scrubPreview: FlayerScrubberPreviewOverride(fraction: fraction, image: picture ? scrubPreviewImage() : nil)) { session in
            if let existing = session.model.media {
                session.model.media = FlayerMediaInfo(
                    title: existing.title, subtitle: existing.subtitle,
                    sourceURL: URL(string: "https://media.example.invalid/videos/alpine-trail.mp4"),
                    isLive: false, isAudioOnly: false, container: existing.container,
                    videoCodec: existing.videoCodec, videoProfile: existing.videoProfile, bitDepth: existing.bitDepth,
                    width: existing.width, height: existing.height, framesPerSecond: existing.framesPerSecond,
                    audioCodec: existing.audioCodec, audioChannels: existing.audioChannels, audioSampleRate: existing.audioSampleRate,
                    bitrate: existing.bitrate, hardwareDecoding: existing.hardwareDecoding, engine: existing.engine, renderer: existing.renderer
                )
            }
            session.model.bufferedRanges = [0...(18 * 60 + 42 + 120)]
            session.controller.item.begin(generation: generation)
            session.controller.item.known(title: "Alpine Trail 4K", kind: .driveFile)
            session.controller.item.setStage(.ready)
            session.controller.remoteCacheStatus.begin(generation: generation, totalLength: totalBytes, persistent: true)
            session.controller.remoteCacheStatus.update(
                generation: generation,
                coveredRanges: cachedRanges,
                progress: RemoteCacheProgress(bytesPresent: 520_000_000, totalLength: totalBytes, bytesPerSecond: 0)
            )
        }
        built.notes.append("Network video fixture with two cached byte ranges merged into the timeline buffered tint; hover seeded at \(Int(fraction * 100)) % (\(picture ? "cached position with picture" : "uncached position, time only")).")
        return built
    }

    /// What the real window stacks directly above its canvas: the engine's video view. A generated frame when the
    /// surface is photographed over video, otherwise the opaque black view the engine leaves there without a picture.
    static func videoLayer(_ env: FlayerRenderEnv) -> NSView {
        if let frame = env.frame { return FlayerRenderFrameView(frame: frame) }
        return FlayerRenderVideoStandIn()
    }

    /// The room starts empty for every picture and its grounds are made in place: a capture does not wait for work off the main actor.
    static func prepareGround(_ session: FlayerSession, _ env: FlayerRenderEnv) {
        let stage = session.ui.stage
        if let drawn = stage.provider as? FlayerRenderStills { stage.provider = drawn.base }
        stage.makesInPlace = true
        stage.isDark = env.appearance == .dark
        stage.reading = .system
        stage.reset()
    }

    static func pin(_ view: NSView, in parent: NSView, topAndBottom inset: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor), view.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            view.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset), view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset),
        ])
    }
}
