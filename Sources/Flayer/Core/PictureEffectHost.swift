import Foundation
import Observation

/// The player behind `PictureEffectController`: the coordinator's model for media facts and phase, mpv for
/// on-demand properties, the video service for applying shaders.
@MainActor
final class CoordinatorPictureEffectHost: PictureEffectHost {
    private weak var video: FlayerVideoCommandService?
    private let tracker = ObservationTracker()
    private var sizeHandler: (@MainActor () -> Void)?
    private weak var observedRenderer: MPVRenderer?

    init(video: FlayerVideoCommandService) { self.video = video }

    private var coordinator: PlaybackCoordinator? { video?.coordinatorForEffects }

    var supportsEffects: Bool {
        guard let c = coordinator else { return false }
        return c.model.engine == .mpv && c.mpv != nil && !c.configuration.softwareRendering && c.originalSource != nil
    }

    var coreIdentity: ObjectIdentifier? { coordinator?.mpv.map(ObjectIdentifier.init) }
    var qualityCeiling: Int { coordinator?.configuration.videoQuality.shaderCeiling ?? 3 }

    var media: PictureEffectMedia? {
        guard let c = coordinator, let info = c.model.media else { return nil }
        var facts = PictureEffectMedia(sourceURL: info.sourceURL, width: info.width, height: info.height, frameRate: info.framesPerSecond,
                                       isHDR: info.hdr != .sdr, bitDepth: info.bitDepth, codec: info.videoCodec, isLive: info.isLive,
                                       isAudioOnly: info.isAudioOnly || info.isStillImage, duration: c.model.duration)
        if let url = info.sourceURL, url.isFileURL {
            facts.fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        }
        return facts
    }

    var playback: PictureEffectPlayback {
        guard let c = coordinator else { return .init() }
        return .init(isPlaying: c.model.phase == .playing, rate: c.model.rate, position: c.model.position)
    }

    /// The layer draws at least once every two seconds while the picture is visible (a still frame plays at 1 fps at
    /// the slowest); a minimised, covered or off-Space window stops drawing.
    var isVideoBeingDrawn: Bool { coordinator?.mpv.map { $0.renderer.secondsSinceLastDraw < 2 } ?? true }

    func number(_ property: String) async -> Double? { await video?.mpvServicesForEffects?.double(property) }

    func flag(_ property: String) async -> Bool? {
        guard let text = await video?.mpvServicesForEffects?.string(property) else { return nil }
        return text == "yes" ? true : text == "no" ? false : nil
    }

    func outputSize() async -> (width: Double, height: Double)? {
        guard let core = coordinator?.mpv else { return nil }
        let size = core.renderer.lastDrawSize
        guard size.width > 0, size.height > 0 else { return nil }
        // The picture sits inside the margins subtitles or the controls reserve.
        func margin(_ name: String) async -> Double { min(max(await number(name) ?? 0, 0), 0.9) }
        let horizontal = await margin("video-margin-ratio-left") + margin("video-margin-ratio-right")
        let vertical = await margin("video-margin-ratio-top") + margin("video-margin-ratio-bottom")
        return (Double(size.width) * max(1 - horizontal, 0.1), Double(size.height) * max(1 - vertical, 0.1))
    }

    func apply(_ plan: PictureEffectPlan?, shaders: Bool, options: Bool) async -> [FlayerVideoCommandService.ShaderFailure] {
        guard let video else { return [] }
        if shaders { try? await video.applyShaders() }
        if options { await video.writePictureEffectOptions(plan) }
        return video.shaderFailures
    }

    func notify(_ text: String) { coordinator?.commandRuntime?.notify(text) }

    func observePlayback(_ handler: @escaping @MainActor () -> Void) {
        guard let c = coordinator else { return }
        tracker.start(reading: { _ = c.model.phase; _ = c.model.rate; _ = c.model.engine; _ = c.model.media?.sourceURL }, handler)
    }

    func observeOutputSize(_ handler: @escaping @MainActor () -> Void) {
        sizeHandler = handler
        guard let renderer = coordinator?.mpv?.renderer else { return }
        observedRenderer = renderer
        renderer.setDrawSizeObserver { Task { @MainActor in handler() } }
    }

    func stopObserving() {
        tracker.stop(); sizeHandler = nil
        observedRenderer?.setDrawSizeObserver(nil); observedRenderer = nil
    }
}

/// Calls a handler whenever something the `reading` closure touches changes (Observation framework). A new
/// `start` or a `stop` retires the previous registration for good: a pending onChange of an older chain does
/// not call the handler and does not register again, so chains never accumulate across files.
@MainActor
final class ObservationTracker {
    private var handler: (@MainActor () -> Void)?
    private var generation = 0

    var isActive: Bool { handler != nil }

    func start(reading: @escaping @MainActor () -> Void, _ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        generation &+= 1
        track(generation, reading)
    }

    func stop() {
        handler = nil
        generation &+= 1
    }

    private func track(_ token: Int, _ reading: @escaping @MainActor () -> Void) {
        guard handler != nil, token == generation else { return }
        withObservationTracking {
            reading()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token, let handler = self.handler else { return }
                handler()
                self.track(token, reading)
            }
        }
    }
}
