import Foundation

/// Applies smart picture-effect selection to the running player: gathers the policy's inputs, applies the
/// plan through the video service (SHA check, tunables, validation and failure notices included), re-plans
/// when the situation changes and steps the level down when rendering cannot keep up.
///
/// Until a settings object is attached (the preferences store does that at launch) the controller is off and
/// the user's own shader chain applies exactly as before. In custom mode it stays out of the way too and the
/// user's stored chain is never touched.
@MainActor
final class PictureEffectController {
    enum Trigger { case open, outputSize, settings, power, bitrate, animeHint, tier }

    // MARK: Tunables of the run-time guard (heuristics of this design, see docs/PICTURE_EFFECTS.md)
    static let outputDebounce = 0.4
    static let sampleInterval = 1.0
    static let guardWindow = 5.0
    static let settleTime = 2.0
    static let lateFrameFraction = 0.05
    static let maximumSpeed = 1.01
    /// A position that moves this far away from the wall clock between two samples was a seek or a stall.
    static let positionJump = 1.0
    static let bitrateProbeDelays = [3.0, 10.0]
    /// dandanplay categories that are animation.
    static let animeTypes: Set<String> = ["tvseries", "tvspecial", "ova", "movie", "web"]

    private let host: any PictureEffectHost
    private let power: any PictureEffectPowerSource
    private let scheduler: any PictureEffectScheduling

    /// Called when the controller itself changes the settings (custom mode after a chain edit, a learned ceiling).
    var onSettingsChange: ((PictureEffectSettings) -> Void)?
    /// Called when the applied plan or its explanation changes, so views can redraw.
    var onPlanChange: (() -> Void)?

    private(set) var settings: PictureEffectSettings?
    private(set) var appliedPlan: PictureEffectPlan?
    private(set) var appliedInputs: PictureEffectInputs?

    // Per-file state, reset on every open.
    private var epoch: UInt64 = 0
    private var failedShaders = Set<String>()
    private var fileCeilingCap: Int?
    private var bitrateKnown = false
    private var bitrateReplanned = false
    private var noticeShown = false
    private var lastPowerState: PictureEffectPowerState?
    /// Core-layer reasons a temporary per-URL anime-chain override cannot be applied.
    enum TemporaryChainRejection: Equatable, Sendable {
        case sourceMismatch
        case effectsUnavailable
        case incompatiblePictureMode
    }

    var onVodChainCleared: (@MainActor (URL) -> Void)?
    private var vodChain: (url: URL, value: PictureEffectAnimeChain, isAllowedURL: (URL) -> Bool)? {
        didSet {
            if let oldValue, oldValue.url != vodChain?.url { onVodChainCleared?(oldValue.url) }
        }
    }

    func temporaryAnimeChainRejection(
        _ value: PictureEffectAnimeChain?,
        for url: URL,
        isAllowedURL: (URL) -> Bool = { _ in true }
    ) -> TemporaryChainRejection? {
        guard host.media?.sourceURL == url, isAllowedURL(url) else { return .sourceMismatch }
        guard value != nil else { return nil }
        guard host.supportsEffects, host.media?.isAudioOnly != true, let settings else { return .effectsUnavailable }
        guard settings.mode != .off, settings.mode != .custom else { return .incompatiblePictureMode }
        return nil
    }

    /// A close may invalidate the source before the caller asks to clear the old temporary choice.
    func clearTemporaryAnimeChain(for url: URL) {
        guard vodChain?.url == url else { return }
        vodChain = nil
        if host.media?.sourceURL == url, isControlling, host.supportsEffects { enqueueEvaluate(.animeHint) }
    }

    /// Temporary explicit anime-chain choice for `url`. Never changes the global mode/chain or overrides off/custom, HDR, thermal or tier limits.
    @discardableResult
    func selectTemporaryAnimeChain(
        _ value: PictureEffectAnimeChain?,
        for url: URL,
        isAllowedURL: @escaping (URL) -> Bool = { _ in true }
    ) -> Bool {
        guard temporaryAnimeChainRejection(value, for: url, isAllowedURL: isAllowedURL) == nil else { return false }
        guard let value else { clearTemporaryAnimeChain(for: url); return true }
        vodChain = (url, value, isAllowedURL)
        if isControlling, host.supportsEffects { enqueueEvaluate(.animeHint) }
        return true
    }
    private var hints: (url: URL, dandan: Bool, genres: Bool)?
    private var sampleTimer: PictureEffectTimer?
    private var debounceTimer: PictureEffectTimer?
    private var probeTimers: [PictureEffectTimer] = []
    private var samples: [(time: TimeInterval, late: Double, position: Double, decoderDrops: Double)] = []
    /// Step-downs of the playing file; a second one in the same file confirms the first.
    private var fileStepDowns = 0
    /// Start of the current quiet period: the last apply, seek or resume.
    private var quietSince: TimeInterval = 0
    private var evaluationToken = 0

    // What was written to the current mpv core.
    private var writtenShaders: [String]?
    private var writtenTunables: [String: [String: Double]] = [:]
    private var writtenOptions: PictureEffectOptions?
    private var writtenCore: ObjectIdentifier?
    /// Something of ours is still in mpv's options; leaving smart mode restores the user's state.
    private var dirty = false

    private var tail: Task<Void, Never>?
    private var observing = false

    init(host: any PictureEffectHost, power: any PictureEffectPowerSource, scheduler: any PictureEffectScheduling) {
        self.host = host; self.power = power; self.scheduler = scheduler
    }

    // MARK: State for the video service and the interface

    /// True when the controller, not the user's chain, decides the shaders.
    var isControlling: Bool { settings.map { $0.mode != .custom } ?? false }
    var mode: PictureEffectMode { settings?.mode ?? .custom }

    /// The shader list mpv should hold while the controller is in charge (empty until a plan exists).
    var shaderOverride: (ids: [String], tunables: [String: [String: Double]])? {
        guard isControlling else { return nil }
        return (appliedPlan?.shaders ?? [], appliedPlan?.tunables ?? [:])
    }

    /// The deband set the plan wants, for the legacy video transaction that also writes `deband`.
    var plannedDeband: MPVDebandSet? { isControlling ? appliedPlan?.options.debandSet : nil }

    /// "what is active and why", or why nothing is.
    var statusLine: String {
        guard let plan = appliedPlan, isControlling else { return FL("等待片源信息") }
        return plan.explanation
    }

    /// Waits for everything queued so far. Tests use it after triggering work.
    func waitForIdle() async {
        while let current = tail {
            await current.value
            if tail == current { break }
        }
    }

    @discardableResult
    private func enqueue(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        tail = task
        return task
    }

    // MARK: Settings

    /// New settings from the preferences store. Changes that matter re-plan; learned ceilings alone do not.
    func apply(settings new: PictureEffectSettings) {
        guard new != settings else { return }
        let old = settings
        settings = new
        let relevant = old == nil || old!.mode != new.mode || old!.animeChain != new.animeChain
            || old!.sharpenLevel != new.sharpenLevel || old!.limitOnBattery != new.limitOnBattery
        guard relevant else { return }
        settingsDidChange(wasControlling: old.map { $0.mode != .custom } ?? false)
    }

    private func settingsDidChange(wasControlling: Bool) {
        if mode == .custom || mode == .off { vodChain = nil }
        let token = epoch
        if !isControlling {
            guard wasControlling else { return }
            cancelTimers()
            enqueue { [self] in await restoreUserState(epoch: token) }
        } else {
            enqueue { [self] in await evaluate(.settings, epoch: token) }
        }
    }

    private func update(_ change: (inout PictureEffectSettings) -> Void) {
        guard var next = settings else { return }
        change(&next)
        guard next != settings else { return }
        settings = next
        onSettingsChange?(next)
    }

    /// The user picked a preset or edited the chain: their chain applies from now on.
    func userEditedShaderChain() {
        guard let settings, settings.mode != .custom else { return }
        update { $0.mode = .custom }
        settingsDidChange(wasControlling: true)
    }

    func clearLearnedCeilings() {
        // Only what is remembered goes; the playing file keeps its own cap, it must not step back up.
        update { $0.learnedCeilings = [:]; $0.pendingCeilings = [:] }
        if isControlling { enqueueEvaluate(.settings) }
    }

    /// The quality tier changed: it rewrote the scaler options and moves the ceiling.
    func qualityTierDidChange() {
        writtenOptions = nil
        if isControlling { enqueueEvaluate(.tier) }
    }

    private func enqueueEvaluate(_ trigger: Trigger) {
        let token = epoch
        enqueue { [self] in await evaluate(trigger, epoch: token) }
    }

    // MARK: File lifecycle

    /// A file finished opening on the mpv engine.
    func fileDidOpen() async {
        epoch &+= 1
        let token = epoch
        cancelTimers()
        failedShaders = []; fileCeilingCap = nil; fileStepDowns = 0; bitrateKnown = false; bitrateReplanned = false; noticeShown = false
        samples = []; evaluationToken += 1
        if let hints, hints.url != host.media?.sourceURL { self.hints = nil }
        if let vodChain, temporaryAnimeChainRejection(vodChain.value, for: vodChain.url, isAllowedURL: vodChain.isAllowedURL) != nil { self.vodChain = nil }
        if host.coreIdentity != writtenCore { writtenShaders = nil; writtenCore = host.coreIdentity }
        writtenOptions = nil
        stopObserving()          // registered again by the evaluation, on the renderer of the current core
        let task = enqueue { [self] in
            guard epoch == token else { return }
            guard isControlling else { await restoreUserState(epoch: token); return }
            guard host.supportsEffects else { return }
            await evaluate(.open, epoch: token)
            scheduleBitrateProbes(epoch: token)
        }
        await task.value
    }

    /// Engine switch, close or a media change: nothing of ours may keep running.
    private func cancelAll() {
        vodChain = nil
        epoch &+= 1
        cancelTimers()
        stopObserving()
        samples = []
        appliedPlan = nil; appliedInputs = nil
        // Whatever the next apply does, the core must be told again: other commands may rewrite its shaders meanwhile.
        writtenShaders = nil; writtenTunables = [:]; writtenOptions = nil
        onPlanChange?()
    }

    private func cancelTimers() {
        sampleTimer?.cancel(); sampleTimer = nil
        debounceTimer?.cancel(); debounceTimer = nil
        probeTimers.forEach { $0.cancel() }; probeTimers = []
    }

    private func startObserving() {
        guard !observing else { return }
        observing = true
        host.observePlayback { [weak self] in self?.playbackDidChange() }
        host.observeOutputSize { [weak self] in self?.outputSizeMayHaveChanged() }
        power.startObserving { [weak self] in
            guard let self, self.isControlling, self.host.supportsEffects else { return }
            // The battery level alone changes every minute; only a different power state is worth a re-plan.
            guard self.power.state != self.lastPowerState else { return }
            self.enqueueEvaluate(.power)
        }
    }

    private func stopObserving() {
        guard observing else { return }
        observing = false
        host.stopObserving()
        power.stopObserving()
    }

    // MARK: Triggers

    /// The picture's pixel size may have changed (resize, full screen): re-plan after it settles.
    func outputSizeMayHaveChanged() {
        guard isControlling, host.supportsEffects else { return }
        // Resizing re-renders every shader pass at a changing size: late frames now say nothing about the plan.
        noteDisturbance()
        debounceTimer?.cancel()
        let token = epoch
        debounceTimer = scheduler.schedule(after: Self.outputDebounce) { [weak self] in
            guard let self, self.epoch == token else { return }
            self.debounceTimer = nil
            self.enqueueEvaluate(.outputSize)
        }
    }

    /// The video pipeline was reinitialised (resize, a filter or deband rewrite): the guard starts a new quiet period.
    func noteDisturbance() {
        samples = []
        quietSince = scheduler.now
    }

    func noteDandanplayMatch(type: String?, media: URL) {
        let anime = Self.animeTypes.contains(type?.lowercased() ?? "")
        noteHint(media: media) { $0.dandan = anime }
    }

    func noteMediaServerGenres(_ genres: [String], media: URL) {
        let anime = genres.contains { genre in
            let g = genre.lowercased()
            return g.contains("anime") || g.contains("animation") || g.contains("动画")  // l10n-ignore: matched against the server's genre names
        }
        noteHint(media: media) { $0.genres = anime }
    }

    private func noteHint(media: URL, _ change: (inout (url: URL, dandan: Bool, genres: Bool)) -> Void) {
        let before = hints.map { $0.url == host.media?.sourceURL && ($0.dandan || $0.genres) } ?? false
        var next = hints?.url == media ? hints! : (url: media, dandan: false, genres: false)
        change(&next)
        hints = next
        let after = next.url == host.media?.sourceURL && (next.dandan || next.genres)
        if before != after, isControlling, host.supportsEffects { enqueueEvaluate(.animeHint) }
    }

    private func scheduleBitrateProbes(epoch token: UInt64) {
        guard !bitrateKnown else { return }
        probeTimers = Self.bitrateProbeDelays.map { delay in
            scheduler.schedule(after: delay) { [weak self] in
                guard let self, self.epoch == token, !self.bitrateKnown else { return }
                self.enqueue { await self.bitrateProbe(epoch: token) }
            }
        }
    }

    private func bitrateProbe(epoch token: UInt64) async {
        guard token == epoch, !bitrateKnown, await streamBitrate() != nil else { return }
        bitrateKnown = true
        probeTimers.forEach { $0.cancel() }; probeTimers = []
        guard !bitrateReplanned else { return }
        bitrateReplanned = true
        await evaluate(.bitrate, epoch: token)
    }

    // MARK: Planning

    private func evaluate(_ trigger: Trigger, epoch token: UInt64) async {
        guard token == epoch, let settings, settings.mode != .custom, host.supportsEffects else { return }
        startObserving()
        evaluationToken += 1
        let ticket = evaluationToken
        let built = await buildInputs(settings: settings)
        guard token == epoch, ticket == evaluationToken else { return }
        // Until the renderer has drawn, nothing is known about scaling: keep what is there and wait for the draw size.
        guard var inputs = built else { return }
        // Every pass adds at least one failed shader or ends the loop, so the bound only guards against a bug.
        for _ in 0..<16 {
            inputs.unavailableShaders = failedShaders
            guard let plan = PictureEffectPolicy.plan(inputs) else { return }
            let shadersChanged = writtenShaders != plan.shaders || writtenTunables != plan.tunables
            let optionsChanged = writtenOptions != plan.options
            guard plan != appliedPlan || shadersChanged || optionsChanged else { return }
            let changed = plan != appliedPlan
            appliedPlan = plan; appliedInputs = inputs
            guard shadersChanged || optionsChanged else {
                // Only the explanation moved (a different ratio on the same rung): nothing to write.
                if changed { onPlanChange?() }
                break
            }
            dirty = true
            let failures = await host.apply(plan, shaders: shadersChanged, options: optionsChanged)
            guard token == epoch, ticket == evaluationToken else { return }
            if shadersChanged { writtenShaders = plan.shaders; writtenTunables = plan.tunables }
            if optionsChanged { writtenOptions = plan.options }
            writtenCore = host.coreIdentity
            quietSince = scheduler.now
            samples = []
            if changed { onPlanChange?() }
            let failed = Set(failures.map(\.id)).intersection(plan.shaders)
            if failed.isEmpty || failed.isSubset(of: failedShaders) { break }
            failedShaders.formUnion(failed)
        }
        armGuard()
    }

    /// The stream's own bitrate: mpv's per-track demuxer estimate first (available right after the file starts),
    /// then the running `video-bitrate`.
    private func streamBitrate() async -> Double? {
        for property in ["current-tracks/video/demux-bitrate", "video-bitrate"] {
            if let rate = await host.number(property), rate > 0, rate.isFinite { return rate }
        }
        return nil
    }

    /// The frames per second the renderer has to produce. Deinterlacing that outputs one frame per field doubles the
    /// container's rate (mpv reports 12.5 for a 1080i25 file and 25 for the filter's output): use the output rate then,
    /// so the frame-rate class, the guard's expectation and the learned key describe the real load.
    private func renderedFrameRate(container: Double?) async -> Double? {
        guard let container, container.isFinite, container > 0 else { return container }
        let output = await host.number("estimated-vf-fps")
        if let output, output.isFinite, output >= container * 1.5, output <= container * 2.5 { return output }
        if output == nil || output! <= 0, await host.flag("deinterlace") == true { return container * 2 }
        return container
    }

    private func buildInputs(settings: PictureEffectSettings) async -> PictureEffectInputs? {
        let facts = host.media
        let displayWidth = await host.number("dwidth"), displayHeight = await host.number("dheight")
        let width = displayWidth.flatMap { $0 > 0 ? $0 : nil } ?? Double(facts?.width ?? 0)
        let height = displayHeight.flatMap { $0 > 0 ? $0 : nil } ?? Double(facts?.height ?? 0)
        guard let output = await host.outputSize() else { return nil }
        var i = PictureEffectInputs(sourceWidth: width, sourceHeight: height, outputWidth: output.width, outputHeight: output.height)
        if let w = await host.number("width"), let h = await host.number("height"), w > 0, h > 0 { i.codedWidth = w; i.codedHeight = h }
        let containerRate = await host.number("container-fps")
        i.frameRate = await renderedFrameRate(container: containerRate.flatMap { $0 > 0 ? $0 : nil } ?? facts?.frameRate)
        i.isHDR = facts?.isHDR ?? false
        i.bitDepth = facts?.bitDepth
        i.codec = facts?.codec
        i.isLive = facts?.isLive ?? false
        i.isNetworkSource = facts?.isNetworkSource ?? false
        if let rate = await streamBitrate() {
            i.bitrate = rate; bitrateKnown = true
        } else if facts?.isNetworkSource == false, let size = facts?.fileSize, let duration = facts?.duration, duration > 1, size > 0 {
            // A local file, last resort: its average rate (it includes audio and everything else in the container).
            i.bitrate = Double(size) * 8 / duration
        }
        let hinted = hints.map { $0.url == facts?.sourceURL && ($0.dandan || $0.genres) } ?? false
        i.animeHint = settings.mode == .anime ? .explicit : (hinted ? .likely : .none)
        let state = power.state
        lastPowerState = state
        i.lowPowerMode = state.lowPowerMode; i.thermal = state.thermal; i.onBattery = state.onBattery
        i.limitOnBattery = settings.limitOnBattery
        i.tierCeiling = host.qualityCeiling
        i.gpuClass = power.gpuClass
        i.mode = settings.mode; i.animeChain = settings.animeChain; i.sharpenLevel = settings.sharpenLevel
        if let choice = vodChain, choice.url == facts?.sourceURL, i.mode != .off, i.mode != .custom {
            i.mode = .anime; i.animeChain = choice.value; i.animeHint = .explicit
        }
        if facts?.isAudioOnly == true { i.mode = .off }
        let learned = PictureEffectSettings.learnedKey(for: i).flatMap { settings.learnedCeilings[$0] }
        i.learnedCeiling = [learned, fileCeilingCap].compactMap { $0 }.min()
        return i
    }

    // MARK: Leaving the controller's care

    private func restoreUserState(epoch token: UInt64) async {
        guard token == epoch else { return }
        appliedPlan = nil; appliedInputs = nil
        guard dirty, host.supportsEffects else { onPlanChange?(); return }
        _ = await host.apply(nil, shaders: true, options: true)
        guard token == epoch else { return }
        dirty = false
        writtenShaders = nil; writtenTunables = [:]; writtenOptions = nil
        stopObserving()
        onPlanChange?()
    }

    // MARK: Run-time guard

    private func playbackDidChange() {
        guard host.supportsEffects else {
            if appliedPlan != nil || observing || vodChain != nil { cancelAll() }
            return
        }
        if let vodChain, vodChain.url != host.media?.sourceURL || host.media?.isAudioOnly == true {
            self.vodChain = nil
        }
        samples = []
        quietSince = scheduler.now
        armGuard()
    }

    /// Samples once per second while the picture plays normally with a level above 1; nothing runs otherwise.
    private func armGuard() {
        sampleTimer?.cancel(); sampleTimer = nil
        guard isControlling, let plan = appliedPlan, plan.level > 1, host.supportsEffects, host.playback.isPlaying else { return }
        let token = epoch
        sampleTimer = scheduler.schedule(after: Self.sampleInterval) { [weak self] in
            guard let self, self.epoch == token else { return }
            self.sampleTimer = nil
            self.enqueue { await self.guardTick(epoch: token) }
        }
    }

    private func guardTick(epoch token: UInt64) async {
        guard token == epoch, isControlling, let plan = appliedPlan, let inputs = appliedInputs, plan.level > 1,
              host.supportsEffects else { return }
        let playback = host.playback
        guard playback.isPlaying, playback.rate <= Self.maximumSpeed else { samples = []; return }   // re-armed when playback changes
        // A fair or worse thermal state, or a video that is not being drawn (minimised, covered, another Space), says
        // nothing about the plan: wait for the machine to cool or the picture to come back.
        if power.state.thermal >= .fair || !host.isVideoBeingDrawn {
            samples = []; quietSince = scheduler.now; armGuard(); return
        }
        let now = scheduler.now
        // A seek, in progress or completed since the last sample, restarts the quiet period.
        var seeking = await host.flag("seeking") == true
        if let last = samples.last, abs((playback.position - last.position) - (now - last.time) * playback.rate) > Self.positionJump {
            seeking = true
        }
        guard token == epoch, appliedPlan == plan else { return }
        if seeking { quietSince = now; samples = []; armGuard(); return }
        guard now - quietSince >= Self.settleTime else { samples = []; armGuard(); return }
        guard let drops = await host.number("frame-drop-count"), let delayed = await host.number("vo-delayed-frame-count") else {
            armGuard(); return        // counters that cannot be read leave the window as it is
        }
        guard token == epoch, isControlling, appliedPlan == plan else { return }
        let late = drops + delayed
        let decoderDrops = await host.number("decoder-frame-drop-count") ?? 0
        guard token == epoch, isControlling, appliedPlan == plan else { return }
        samples.append((now, late, playback.position, decoderDrops))
        // The reference sample is the newest one that is at least a full window old.
        if let reference = samples.last(where: { now - $0.time >= Self.guardWindow }) {
            samples.removeAll { $0.time < reference.time }
            // Frames the decoder dropped are not the shaders' doing (software decoding, a slow stream): no verdict.
            if decoderDrops > reference.decoderDrops { samples = []; armGuard(); return }
            // Judging needs the real frame rate; a stream that does not report one is left alone.
            let measured = await host.number("estimated-vf-fps")
            guard token == epoch, isControlling, appliedPlan == plan else { return }
            guard let fps = inputs.frameRate.flatMap({ $0 > 0 ? $0 : nil }) ?? measured.flatMap({ $0 > 0 && $0.isFinite ? $0 : nil }) else {
                armGuard(); return
            }
            let expected = fps * (now - reference.time)
            if late - reference.late > Self.lateFrameFraction * expected {
                await stepDown(from: plan, inputs: inputs, epoch: token)
                return
            }
        }
        armGuard()
    }

    private func stepDown(from plan: PictureEffectPlan, inputs: PictureEffectInputs, epoch token: UInt64) async {
        guard let step = PictureEffectPolicy.stepDownStep(from: inputs, currentLevel: plan.level) else { armGuard(); return }
        fileCeilingCap = [fileCeilingCap, step.learnedCeiling].compactMap { $0 }.min()
        // One slow window is not proof (a background job, a thermal dip): the ceiling is remembered only when a second
        // window of this file, or a step-down for the same kind of material in an earlier file, says the same.
        if let key = PictureEffectSettings.learnedKey(for: inputs) {
            let confirmed = fileStepDowns > 0 || settings?.pendingCeilings[key] != nil
            update {
                if confirmed {
                    $0.learnedCeilings[key] = min($0.learnedCeilings[key] ?? 3, $0.pendingCeilings[key] ?? 3, step.learnedCeiling)
                    $0.pendingCeilings[key] = nil
                } else {
                    $0.pendingCeilings[key] = min($0.pendingCeilings[key] ?? 3, step.learnedCeiling)
                }
            }
        }
        fileStepDowns += 1
        if !noticeShown { noticeShown = true; host.notify(FL("画面效果已自动降一档：渲染跟不上")) }
        samples = []
        evaluationToken += 1
        let ticket = evaluationToken
        let newPlan = step.plan
        let shadersChanged = writtenShaders != newPlan.shaders || writtenTunables != newPlan.tunables
        let optionsChanged = writtenOptions != newPlan.options
        var next = inputs
        next.learnedCeiling = [inputs.learnedCeiling, step.learnedCeiling].compactMap { $0 }.min()
        appliedPlan = newPlan; appliedInputs = next
        _ = await host.apply(newPlan, shaders: shadersChanged, options: optionsChanged)
        guard token == epoch, ticket == evaluationToken else { return }
        if shadersChanged { writtenShaders = newPlan.shaders; writtenTunables = newPlan.tunables }
        if optionsChanged { writtenOptions = newPlan.options }
        quietSince = scheduler.now
        onPlanChange?()
        armGuard()
    }
}
