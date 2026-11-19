import Foundation

/// Applies the sound modes to the running player: gathers what the policy reads (settings, the output device, the content,
/// the engine, the loudness the meter measured), calls the pure `AudioEffectPolicy`, and moves the labelled filter instances,
/// `audio-channels` and the delay ledger to the plan. Built like `PictureEffectController`: everything outside goes through
/// `AudioEffectHost`, the device monitor, the clock and the surround capability, so tests fake all of it.
///
/// Rules this class keeps (audio-spec sections 1, 2, 6, 12 and audio-08 section 5):
/// - It changes only what differs from the plan it applied last; an unchanged instance is never rewritten, so mpv keeps it.
/// - A stateful instance (`@norm`, `@mi`) is never removed during live playback (bypassed), and a live loudness strength moves
///   by `af-command` on the running `dynaudnorm`, not by a rebuild that would be seconds of silence.
/// - The meter is read about once a second, only while playing on the mpv line, never on a paused or passthrough player.
/// - The loudness window drives a re-plan only when the live jump verdict flips (the policy's own hysteresis), at most every few
///   seconds, and never twice within the dwell time: the plan does not flap.
/// - A device change re-applies the device-dependent parts and the delay; it does not depend on mpv reloading its output and
///   never forces one.
///
/// Until settings are attached (the preferences store does that at launch) the controller is inert: nothing is written.
@MainActor
final class AudioEffectController {
    enum Trigger { case open, settings, device, engine, track, layout, loudness, memory, passthrough }

    /// The availability states of audio-ui-design 1.6 (the first that applies), plus the wait for the first stream information.
    enum Availability: Equatable { case noMedia, passthrough, avfoundation, waitingForSource, normal }

    /// What the device row of the inspector shows.
    struct DeviceRow: Equatable {
        var uid: String
        var name: String
        /// The effective class (the user's correction, or the recognised one).
        var deviceClass: AudioDeviceClass
        var automaticClass: AudioDeviceClass
        /// The classifier knew what it was (false: "没认出类型").
        var recognised: Bool
        var classOverridden: Bool
        var transportTitle: String
        /// The remembered device delay, seconds.
        var delayOffset: Double
        var surroundOverride: Bool?
        var symbol: String
        /// The caption of audio-ui-design 1.5, parts joined with " · ".
        var caption: String
        /// Structured parts of `caption` before `captionSeparator` is inserted.
        var captionParts: [String] = []
    }

    /// What the 当前响度 row and the HUD 响度 row show.
    struct LoudnessReadout: Equatable {
        /// False on AVFoundation, with passthrough, without media, and in 原声 (no meter runs there).
        var isVisible: Bool
        /// Playback is paused (and only then: loading and buffering keep the last values or a dash): the meter does not run ("暂停时不测量").
        var isPaused: Bool
        var shortTerm: Double?
        var spread: Double?
        var target: Double?
        var levelWord: String?
        /// The 起伏大 chip.
        var showsJumpChip: Bool
    }

    // MARK: Tunables (heuristics of this design; change them together with their tests)

    /// The meter is read this often while playing.
    static let meterInterval = 1.0
    /// Short-term values older than this do not count for the spread.
    static let spreadWindow = 30.0
    static let minimumSamplesForSpread = 5
    /// Readings at or below this are "nothing measured yet" (ebur128 starts near -120).
    static let silenceFloor = -70.0
    /// A loudness-driven re-plan is looked at no more often than this.
    static let loudnessReplanInterval = 5.0
    /// After a loudness-driven change of the plan no other one follows within this time.
    static let flipDwell = 20.0
    /// When the stream information is not there yet, the plan is tried again after these waits.
    static let layoutRetryDelays = [0.5, 1.0, 2.0, 4.0, 8.0]
    static let normalizerLabel = AudioChainLabel.norm
    /// The filter inside the normaliser's graph that `af-command` is sent to: without a target mpv sends it to every filter of the graph,
    /// and the graph's own source and sink refuse it.
    static let normalizerFilter = "dynaudnorm"

    private let host: any AudioEffectHost
    private let monitor: AudioDeviceMonitor
    private let memory: AudioDeviceMemoryStore
    private let scheduler: any AudioEffectScheduling
    private let surround: any AudioSurroundProviding

    /// Called when the controller itself changes the settings (the switch to custom, a strength).
    var onSettingsChange: ((AudioEffectSettings) -> Void)?
    /// Called when anything the interface shows changed.
    var onStateChange: (() -> Void)?
    /// Counts what `onStateChange` reports, so that SwiftUI views refresh (`AudioEffectInspecting`).
    let changes = AudioEffectStateChanges()

    private(set) var settings: AudioEffectSettings?
    private(set) var appliedPlan: AudioEffectPlan?
    private(set) var appliedInputs: AudioEffectInputs?
    /// The text a notice waits with while playback is paused.
    private(set) var pendingNotice: String?
    private(set) var meterSample: AudioMeterSample?
    /// The last apply failed (mpv refused a graph); the previous chain is intact.
    private(set) var applyFailed = false
    private(set) var isWaitingForSource = false

    // Per-file state, reset on every open.
    private var epoch: UInt64 = 0
    private var levels: [(time: TimeInterval, value: Double)] = []
    private var measured: AudioMeasuredLoudness?
    private var jumpWasLarge = false
    private var lastLoudnessEvaluation: TimeInterval?
    private var lastLoudnessFlip: TimeInterval?
    private var layoutRetries = 0
    private var layoutTimer: AudioEffectTimer?
    private var meterTimer: AudioEffectTimer?
    private var forceWrite = true
    private var lastPlayback: AudioEffectPlayback?
    private var observing = false
    private var hasHadMedia = false

    // What this controller has put into the player.
    private var written: [AudioChainLabel: String] = [:]
    private var bypassed: Set<AudioChainLabel> = []
    private var writtenCore: ObjectIdentifier?
    /// The graph the normaliser really runs when a live strength change moved it by command (the chain still holds `written[.norm]`).
    private var normRunning: String?
    private var normEnabled = true
    /// The `audio-channels` request of ours that mpv holds now (nil: none of ours).
    private var channelsOurs: AudioChannelRequest?
    private var delayWritten: AudioDelayTerms?
    /// The delay total is written again regardless of change (every open, an engine switch, a passthrough change).
    private var delayForce = true
    private var deviceChange: (previous: AudioDeviceFacts?, token: UInt64)?

    private var tail: Task<Void, Never>?
    private var started = false

    init(host: any AudioEffectHost, monitor: AudioDeviceMonitor, memory: AudioDeviceMemoryStore, scheduler: any AudioEffectScheduling,
         surround: any AudioSurroundProviding) {
        self.host = host; self.monitor = monitor; self.memory = memory; self.scheduler = scheduler; self.surround = surround
    }

    // MARK: Published state

    var mode: AudioEffectMode { settings?.mode ?? .smart }

    var availability: Availability {
        guard host.playback.hasMedia else { return .noMedia }
        if let plan = appliedPlan {
            switch plan.unavailable {
            case .passthrough?: return .passthrough
            case .avfoundation?: return .avfoundation
            case nil: return .normal
            }
        }
        if host.playback.engine == .avfoundation { return .avfoundation }
        if host.passthrough { return .passthrough }
        return isWaitingForSource ? .waitingForSource : .normal
    }

    /// "what is active and why" for the status row ("当前：" is added by the view), or why nothing is.
    var statusLine: String {
        guard host.playback.hasMedia, let plan = appliedPlan else {
            if host.playback.hasMedia, host.playback.engine == .avfoundation { return AudioEffectPolicy.plan({ var i = AudioEffectInputs(content: .stereo); i.engine = .avfoundation; return i }()).statusLine }
            return AudioEffectPolicy.waitingText
        }
        return plan.statusLine
    }

    /// Structured pieces of the HUD 音效 row.
    var hudEffectPieces: [String] {
        guard let plan = appliedPlan, let settings else { return [] }
        return AudioEffectPolicy.hudEffectPieces(mode: settings.mode, plan: plan, device: appliedInputs?.device)
    }

    /// The HUD 音效 row.
    var hudEffect: String? {
        guard let plan = appliedPlan, let settings else { return nil }
        return AudioEffectPolicy.hudEffect(mode: settings.mode, plan: plan, device: appliedInputs?.device)
    }

    /// Structured pieces of the HUD 响度 row (mpv only).
    var hudLoudnessPieces: [String] {
        let readout = loudnessReadout
        guard readout.isVisible || availability == .passthrough else { return ["—"] }
        return AudioEffectPolicy.hudLoudnessPieces(measured: measured, target: readout.target, paused: readout.isPaused, passthrough: availability == .passthrough)
    }

    /// The HUD 响度 row (mpv only).
    var hudLoudness: String {
        let readout = loudnessReadout
        guard readout.isVisible || availability == .passthrough else { return "—" }
        return AudioEffectPolicy.hudLoudness(measured: measured, target: readout.target, paused: readout.isPaused, passthrough: availability == .passthrough)
    }

    /// The device part of the HUD 同步 row; nil when the offset is zero.
    var hudDeviceDelay: String? {
        guard let uid = currentDeviceFacts?.uid, host.playback.engine == .mpv else { return nil }
        return AudioEffectPolicy.hudDeviceDelay(effectiveDeviceOffset(uid: uid))
    }

    /// The offset behind `hudDeviceDelay`, in seconds.
    var hudDeviceDelaySeconds: Double {
        guard let uid = currentDeviceFacts?.uid, host.playback.engine == .mpv else { return 0 }
        return effectiveDeviceOffset(uid: uid)
    }

    var loudnessReadout: LoudnessReadout {
        let playback = host.playback
        let plan = appliedPlan
        let visible = playback.hasMedia && playback.engine == .mpv && !host.passthrough && (plan?.meter ?? false) && plan?.unavailable == nil
        let target = plan?.targetLUFS ?? AudioEffectRecipes.nominalTargetLUFS
        let value = measured?.shortTerm
        return LoudnessReadout(isVisible: visible, isPaused: playback.hasMedia && playback.phase == .paused, shortTerm: value, spread: measured?.spread,
                               target: plan?.targetLUFS, levelWord: value.map { AudioEffectPolicy.levelWord(measured: $0, target: target) },
                               showsJumpChip: AudioEffectPolicy.showsJumpChip(measured))
    }

    var deviceRow: DeviceRow? {
        guard let reading = effectiveReading else { return nil }
        let classification = AudioDeviceClassifier.classify(reading)
        let facts = deviceFacts(for: reading, classification: classification)
        let entry = memory.memory.entry(for: reading.uid)
        let overridden = entry?.classOverride != nil
        let recognised = classification.basis != .unrecognised
        var parts = [facts.transportTitle]
        if !overridden { parts.append(recognised ? Self.recognisedCaption(classification.deviceClass.title) : FL("没认出类型")) }
        let offset = effectiveDeviceOffset(uid: reading.uid)
        if abs(offset) >= 0.005 {
            let seconds = FL("\(FlayerL10n.decimal("%+.2f", offset)) 秒")
            parts.append(FL("设备延迟 \(seconds)"))
        }
        if host.playback.engine == .avfoundation, facts.deviceClass == .airPods, settings?.allowSystemSpatial == true { parts.append(FL("空间音频由系统决定")) }
        return DeviceRow(uid: reading.uid, name: reading.name.isEmpty ? facts.deviceClass.title : reading.name, deviceClass: facts.deviceClass,
                         automaticClass: classification.deviceClass, recognised: recognised, classOverridden: overridden, transportTitle: facts.transportTitle,
                         delayOffset: offset, surroundOverride: entry?.surroundOverride, symbol: AudioDeviceSwitchNotice.symbolName(for: facts),
                         caption: parts.joined(separator: Self.captionSeparator), captionParts: parts)
    }

    // MARK: Device

    /// Between the parts of a caption: the no-break space keeps the dot at the end of a line instead of the start of the next.
    nonisolated static let captionSeparator = "\u{00A0}· "

    /// "识别为 AirPods" / "识别为内置扬声器": the Chinese sentence takes a space only before a Latin word or a number. The other languages
    /// carry their own spacing in their translation.
    static func recognisedCaption(_ title: String, language: FlayerL10n.Language = FlayerL10n.current) -> String {
        let chinese = language == .zhHans || language == .zhHant
        let latinStart = title.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        let shown = (chinese && latinStart ? " " : "") + title
        return FL("识别为\(shown)")
    }

    /// The facts of the output the sound goes to: the device the user picked in the settings, else the default output.
    /// The picked device is read from CoreAudio once and kept (a few synchronous property reads must not run on every body evaluation of the
    /// inspector or the HUD); the copy is dropped when the pick, a device event, the memory or a new file may have changed it.
    private var effectiveReading: AudioDeviceReading? {
        if let uid = host.selectedOutputUID, !uid.isEmpty {
            if let cache = pickedReading, cache.uid == uid { if let reading = cache.reading { return reading } }
            else {
                let reading = monitor.reading(forUID: uid)
                pickedReading = (uid, reading)
                if let reading { return reading }
            }
        }
        return monitor.current
    }

    private var pickedReading: (uid: String, reading: AudioDeviceReading?)?

    private var currentDeviceFacts: AudioDeviceFacts? {
        guard let reading = effectiveReading else { return nil }
        return deviceFacts(for: reading, classification: AudioDeviceClassifier.classify(reading))
    }

    private func deviceFacts(for reading: AudioDeviceReading, classification: AudioDeviceClassification) -> AudioDeviceFacts {
        let effective = memory.memory.effectiveClass(automatic: classification.deviceClass, uid: reading.uid)
        return AudioDeviceFacts(reading: reading, deviceClass: effective)
    }

    /// The device delay that is written: AirPlay applies no mpv offset (audio-07 section 6).
    private func effectiveDeviceOffset(uid: String) -> Double {
        guard let facts = currentDeviceFacts, facts.uid == uid, facts.deviceClass != .airPlay else { return 0 }
        return memory.memory.delayOffset(for: uid)
    }

    // MARK: Lifecycle

    /// Starts watching the output device and the per-device memory. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        monitor.onChange = { [weak self] change in self?.deviceDidSettle(change) }
        memory.onChange = { [weak self] _ in self?.memoryDidChange() }
        monitor.start()
        startObserving()
        let token = epoch
        enqueue { [self] in
            guard epoch == token else { return }
            await writeDelayTerms(plan: nil)
            publish()
        }
    }

    func stop() {
        started = false
        monitor.stop(); monitor.onChange = nil; memory.onChange = nil
        cancelTimers(); stopObserving()
        epoch &+= 1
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

    private func enqueueEvaluate(_ trigger: Trigger) {
        let token = epoch
        enqueue { [self] in await evaluate(trigger, epoch: token) }
    }

    private func publish() { changes.count &+= 1; onStateChange?() }

    // MARK: Settings

    /// New settings from the preferences store. Any change re-plans.
    func apply(settings new: AudioEffectSettings) {
        guard new != settings else { return }
        let first = settings == nil
        settings = new
        host.setLegacyNormalizerSuppressed(new.loudnessMigrated)
        if first { forceWrite = true }
        enqueueEvaluate(.settings)
        publish()
    }

    private func commit(_ next: AudioEffectSettings) {
        guard next != settings else { return }
        settings = next
        onSettingsChange?(next)
        enqueueEvaluate(.settings)
        publish()
    }

    /// The mode menu.
    func setMode(_ mode: AudioEffectMode) {
        guard var next = settings, next.mode != mode else { return }
        next.mode = mode
        commit(next)
    }

    /// A manual edit of an effect dimension (the custom rows): while another mode runs, the mode becomes 自定义 first, seeded with the
    /// values of the plan that is running, then the edit is made.
    func editEffect(_ change: (inout AudioCustomEffects) -> Void) {
        guard var next = settings else { return }
        if next.mode != .custom {
            if let plan = appliedPlan, plan.unavailable == nil { next.custom = plan.customSeed }
            next.mode = .custom
        }
        change(&next.custom)
        commit(next)
    }

    /// The strength inside 夜间: that mode's own parameter, it does not switch to 自定义.
    func setNightStrength(_ strength: AudioEffectStrength) {
        guard var next = settings else { return }
        next.nightStrength = strength
        commit(next)
    }

    /// The strength inside 人声 (same rule).
    func setVoiceStrength(_ strength: AudioEffectStrength) {
        guard var next = settings else { return }
        next.voiceStrength = strength
        commit(next)
    }

    /// The loudness choice of the settings (自动 / 关闭 / 轻 / 强 / 精确); a global choice, not an edit of a dimension.
    func setLoudnessChoice(_ choice: AudioLoudnessChoice) {
        guard var next = settings else { return }
        next.loudness = choice
        commit(next)
    }

    /// The catalog command 音量标准化: switches the loudness that runs now off, or a light one on, the way the settings and the inspector
    /// do. The choice goes where the running mode reads it (the custom choice in 自定义, the global one in 智能, 夜间 and 人声); in 原声,
    /// which runs nothing, it leaves the mode for 自定义 like any manual edit. False when no settings are attached (nothing was changed).
    @discardableResult
    func toggleLoudness() -> Bool {
        guard let current = settings else { return false }
        let running = appliedPlan?.loudness ?? .off
        let target: AudioLoudnessChoice = running == .off ? .light : .off
        switch current.mode {
        case .original: editEffect { $0.loudness = target }
        case .custom: editEffect { $0.loudness = target }
        case .smart, .night, .voice: setLoudnessChoice(target)
        }
        return true
    }

    /// Whether a loudness normaliser is part of the plan that runs now.
    var loudnessRunning: Bool { (appliedPlan?.loudness ?? .off) != .off }

    /// The on/off form of `toggleLoudness` for a switch: does nothing when it already is as asked. False when no settings are attached.
    @discardableResult
    func setLoudnessRunning(_ on: Bool) -> Bool {
        guard settings != nil else { return false }
        if on != loudnessRunning { toggleLoudness() }
        return true
    }

    /// The legacy 音量标准化 switch (older settings panes): it drives the loudness like the catalog command; with no controller or no
    /// attached settings the legacy flag is all there is, so that is written instead.
    static func setLegacyNormalize(_ on: Bool, effects: AudioEffectController?, legacyFlag: (Bool) -> Void) {
        if effects?.setLoudnessRunning(on) != true { legacyFlag(on) }
    }

    /// What the legacy switch shows: the running loudness, or the legacy flag when there is no controller or no attached settings.
    static func legacyNormalizeValue(effects: AudioEffectController?, legacyFlag: Bool) -> Bool {
        guard let effects, effects.settings != nil else { return legacyFlag }
        return effects.loudnessRunning
    }

    /// The legacy audio settings changed (passthrough, output device, the legacy normaliser flag).
    func audioSettingsDidChange() {
        guard settings != nil else { return }
        pickedReading = nil
        forceWrite = true; delayForce = true
        enqueueEvaluate(.passthrough)
    }

    /// The user's own advanced audio processing (their output layout among it) was written: it replaced `audio-channels`.
    func advancedAudioDidApply() {
        guard settings != nil else { return }
        channelsOurs = nil
        enqueueEvaluate(.settings)
    }

    // MARK: Per-device edits (never switch the mode)

    func setDeviceClass(_ deviceClass: AudioDeviceClass?) {
        guard let reading = effectiveReading else { return }
        memory.setClassOverride(deviceClass, uid: reading.uid, name: reading.name, recognised: AudioDeviceClassifier.classify(reading).deviceClass)
    }

    func setDeviceDelay(_ seconds: Double) {
        guard let reading = effectiveReading else { return }
        memory.setDelayOffset(seconds, uid: reading.uid, name: reading.name, recognised: AudioDeviceClassifier.classify(reading).deviceClass)
    }

    func setDeviceSurround(_ enabled: Bool?) {
        guard let reading = effectiveReading else { return }
        memory.setSurroundOverride(enabled, uid: reading.uid, name: reading.name, recognised: AudioDeviceClassifier.classify(reading).deviceClass)
    }

    // MARK: The settings list of remembered devices

    /// The remembered devices for the settings list (by name, then UID).
    var rememberedDevices: [(uid: String, entry: AudioDeviceMemoryEntry)] { memory.memory.remembered }

    /// Forgets one device: it goes back to automatic recognition and no delay. The plan is evaluated again through the memory's change.
    func forgetDevice(uid: String) { memory.remove(uid: uid) }

    /// Forgets every remembered device.
    func forgetAllDevices() { memory.removeAll() }

    /// Where the headphone surround comes from now (the settings pane shows it).
    var surroundProvider: AudioSurroundProvider { surround.provider }
    /// The same with the reason it is what it is (data missing, filter missing, refused): the settings pane words it.
    var surroundResolution: AudioSurroundResolution { surround.resolution }

    private func memoryDidChange() {
        guard settings != nil else { return }
        pickedReading = nil
        // The rows read the memory directly: they show the edit at once, not after the evaluation (which may wait for stream information).
        publish()
        enqueueEvaluate(.memory)
    }

    // MARK: Content hints

    /// Per-item hints go to the facts provider that the host owns.
    func noteMediaServerGenres(_ names: [String], media url: URL?) { (host as? any AudioEffectHintReceiving)?.noteMediaServerGenres(names, media: url) }

    // MARK: File lifecycle

    /// A file finished opening on the mpv engine (every open: local, online video and live).
    func fileDidOpen() async {
        guard settings != nil else { return }
        pickedReading = nil
        epoch &+= 1
        let token = epoch
        cancelTimers()
        levels = []; measured = nil; meterSample = nil; jumpWasLarge = false
        lastLoudnessEvaluation = nil; lastLoudnessFlip = nil; layoutRetries = 0; isWaitingForSource = false
        // mpv builds the audio chain of a new file from the `af` text; whatever a command changed in the old file is gone.
        forceWrite = true; delayForce = true; normRunning = nil; normEnabled = true; channelsOurs = nil; deviceChange = nil
        startObserving()
        let task = enqueue { [self] in await evaluate(.open, epoch: token) }
        await task.value
    }

    /// The same item was loaded again (a live line or quality switch, a stall recovery, a refreshed address): mpv builds the audio chain again from the
    /// `af` text, so a normaliser that was switched off or moved by command runs as the text says. The plan is evaluated again and re-asserts what it wants.
    func streamDidReload() {
        guard settings != nil else { return }
        normRunning = nil; normEnabled = true; delayForce = true
        enqueueEvaluate(.settings)
    }

    private func cancelTimers() {
        layoutTimer?.cancel(); layoutTimer = nil
        meterTimer?.cancel(); meterTimer = nil
    }

    // MARK: Observation

    private func startObserving() {
        guard !observing else { return }
        observing = true
        lastPlayback = host.playback
        host.observePlayback { [weak self] in self?.playbackDidChange() }
    }

    private func stopObserving() {
        guard observing else { return }
        observing = false
        host.stopObserving()
    }

    private func playbackDidChange() {
        guard settings != nil else { return }
        let now = host.playback
        guard let old = lastPlayback else { lastPlayback = now; return }
        guard now != old else { return }
        lastPlayback = now
        if !now.hasMedia {
            epoch &+= 1
            cancelTimers()
            appliedPlan = nil; appliedInputs = nil; measured = nil; meterSample = nil; levels = []; pendingNotice = nil; isWaitingForSource = false
            publish()
            return
        }
        if !old.hasMedia { return }          // the open that follows (`fileDidOpen`) plans it
        if old.engine != now.engine { forceWrite = true; delayForce = true; enqueueEvaluate(.engine) }
        else if old.audioTrack != now.audioTrack { enqueueEvaluate(.track) }
        else if old.audioChannels != now.audioChannels { enqueueEvaluate(.layout) }
        else if old.isLive != now.isLive { forceWrite = true; enqueueEvaluate(.settings) }
        if old.phase != now.phase { phaseDidChange(from: old.phase, to: now.phase) }
        publish()
    }

    private func phaseDidChange(from old: AudioEffectPlayback.Phase, to new: AudioEffectPlayback.Phase) {
        if new == .playing {
            scheduleMeter()
            if let text = pendingNotice, let symbol = pendingNoticeSymbol {
                pendingNotice = nil; pendingNoticeSymbol = nil
                host.announce(text, symbol: symbol)
            }
        } else {
            meterTimer?.cancel(); meterTimer = nil
        }
    }

    private var pendingNoticeSymbol: String?

    // MARK: Device change

    private func deviceDidSettle(_ change: AudioDeviceChange) {
        guard settings != nil else { return }
        pickedReading = nil
        // Only the default output matters when the user did not pick a device of their own.
        let previous = change.previous.map { deviceFacts(for: $0, classification: AudioDeviceClassifier.classify($0)) }
        // A newer change drops a notice that was waiting for playback.
        pendingNotice = nil; pendingNoticeSymbol = nil
        let token = epoch
        delayForce = true          // the delay total is written again on every device switch
        // A device the user picked in the settings keeps the sound, whatever the default output does: the plan is looked at again
        // (it is the same), but nothing was switched, so there is no notice.
        let pinned = host.selectedOutputUID.map { !$0.isEmpty && monitor.reading(forUID: $0) != nil } ?? false   // one read per settled change
        deviceChange = pinned ? nil : (previous, token)
        enqueueEvaluate(.device)
    }

    // MARK: Evaluation

    private func evaluate(_ trigger: Trigger, epoch token: UInt64) async {
        guard token == epoch, let settings else { return }
        let playback = host.playback
        lastPlayback = playback
        guard playback.hasMedia else {
            appliedPlan = nil; appliedInputs = nil; isWaitingForSource = false
            await writeDelayTerms(plan: nil)
            publish()
            return
        }
        var content = AudioContentFacts(channelCount: 2, layoutName: "stereo")
        if playback.engine == .mpv, !host.passthrough {
            guard let facts = await host.contentFacts() else { return }
            guard token == epoch else { return }
            if !facts.hasLayout {
                // No stream information yet: wait ("等待片源信息"), try again soon, and keep the delay right meanwhile.
                isWaitingForSource = true
                appliedPlan = nil; appliedInputs = nil
                await writeDelayTerms(plan: nil)
                scheduleLayoutRetry(token: token)
                publish()
                return
            }
            content = facts
        }
        isWaitingForSource = false
        layoutTimer?.cancel(); layoutTimer = nil

        var inputs = AudioEffectInputs(content: content, settings: settings, device: currentDeviceFacts)
        inputs.engine = playback.engine
        inputs.passthrough = host.passthrough
        inputs.userChannelsAutomatic = host.userChannelsAutomatic
        // The switch is the user's word that the system is in charge of spatial sound: the app's own surround is withheld whichever engine plays.
        inputs.systemSpatialActive = settings.allowSystemSpatial
        inputs.deviceSurroundOverride = effectiveReading.flatMap { memory.memory.surroundOverride(for: $0.uid) }
        inputs.surroundProvider = surround.provider
        inputs.measured = measured
        inputs.jumpWasLarge = jumpWasLarge
        inputs.deviceDelayOffset = effectiveReading.map { effectiveDeviceOffset(uid: $0.uid) } ?? 0
        var plan = AudioEffectPolicy.plan(inputs)
        let previousPlan = appliedPlan
        // The surround graph runs on silence first (once per graph). One that cannot be built is not written: the provider gives itself up and the
        // plan is made again without it (dialogue-first downmix, "耳机环绕不可用").
        if let graph = plan.instances[.sur] {
            let outcome = await surround.preflight(graph: graph, channels: content.channelCount, sampleRate: content.sampleRate)
            guard token == epoch else { return }
            switch outcome {
            case .passed: break
            case .failed:
                if surround.reportRefusal() {
                    inputs.surroundProvider = surround.provider
                    plan = AudioEffectPolicy.plan(inputs)
                }
            case .couldNotRun:
                // Nothing proved the graph, so it is not written; nothing proved it bad either, so the provider is kept for the next plan.
                inputs.surroundProvider = .unavailable
                plan = AudioEffectPolicy.plan(inputs)
            }
        }
        guard token == epoch else { return }

        var ok = await apply(plan, content: content, inputs: inputs, epoch: token)
        guard token == epoch else { return }
        // A write that carried the surround instance and failed although the dry run passed (mpv refused the value itself): the provider gives itself
        // up and the plan is made again without the instance, once.
        if !ok, plan.instances[.sur] != nil, surround.reportRefusal() {
            inputs.surroundProvider = surround.provider
            plan = AudioEffectPolicy.plan(inputs)
            ok = await apply(plan, content: content, inputs: inputs, epoch: token)
            guard token == epoch else { return }
        }
        applyFailed = !ok
        appliedPlan = plan; appliedInputs = inputs
        if trigger == .loudness, previousPlan?.jumpIsLarge != plan.jumpIsLarge { lastLoudnessFlip = scheduler.now }
        jumpWasLarge = plan.jumpIsLarge
        if trigger == .device { decideNotice(plan: plan, previousPlan: previousPlan, playback: playback) }
        hasHadMedia = true
        scheduleMeter()
        publish()
    }

    private func scheduleLayoutRetry(token: UInt64) {
        layoutTimer?.cancel(); layoutTimer = nil
        guard layoutRetries < Self.layoutRetryDelays.count else { return }
        let wait = Self.layoutRetryDelays[layoutRetries]
        layoutRetries += 1
        layoutTimer = scheduler.schedule(after: wait) { [weak self] in
            guard let self, self.epoch == token else { return }
            self.layoutTimer = nil
            self.enqueueEvaluate(.layout)
        }
    }

    private func decideNotice(plan: AudioEffectPlan, previousPlan: AudioEffectPlan?, playback: AudioEffectPlayback) {
        defer { deviceChange = nil }
        guard let change = deviceChange, let current = currentDeviceFacts else { return }
        let planChanged = previousPlan == nil ? false : (previousPlan!.instances != plan.instances || previousPlan!.channels != plan.channels)
        let inputs = AudioDeviceSwitchNotice.Inputs(previous: change.previous, current: current, planChanged: planChanged, mode: settings?.mode ?? .smart,
                                                    offset: effectiveDeviceOffset(uid: current.uid), paused: !playback.isPlaying, firstOpen: !hasHadMedia)
        switch AudioDeviceSwitchNotice.decide(inputs) {
        case .none: break
        case .show(let text, let symbol): host.announce(text, symbol: symbol)
        case .deferUntilPlaying(let text, let symbol): pendingNotice = text; pendingNoticeSymbol = symbol
        }
    }

    // MARK: Applying a plan

    private struct Command: Equatable { var command: String; var argument: String }

    private func apply(_ plan: AudioEffectPlan, content: AudioContentFacts, inputs: AudioEffectInputs, epoch token: UInt64) async -> Bool {
        let core = host.coreIdentity
        let force = forceWrite || core != writtenCore
        var ok = true

        if plan.unavailable != nil {
            // Passthrough and the system engine have no `af` chain to write: our instances are forgotten, the next real plan rewrites.
            host.resetChain()
            written = [:]; bypassed = []; normRunning = nil; normEnabled = true
            forceWrite = true
            if channelsOurs != nil { await host.setChannels(nil); channelsOurs = nil }
        } else {
            ok = await applyInstances(plan, live: content.isLive, force: force, core: core, token: token)
            guard token == epoch else { return ok }
            if ok { forceWrite = false; writtenCore = core }
            let want = plan.channels
            if force && want == nil { channelsOurs = nil }
            else if want != channelsOurs { await host.setChannels(want); channelsOurs = want }
        }
        guard token == epoch else { return ok }
        await writeDelayTerms(plan: plan)
        return ok
    }

    private func applyInstances(_ plan: AudioEffectPlan, live: Bool, force: Bool, core: ObjectIdentifier?, token: UInt64) async -> Bool {
        let desired = plan.instances
        var changes = AudioChainChanges(force: force)
        var commands: [Command] = []
        var newNormRunning = normRunning, newNormEnabled = normEnabled
        var normFallback: String?

        for label in AudioChainLabel.allCases {
            let want = desired[label], have = written[label]
            if label == Self.normalizerLabel, live, !force, have != nil {
                // A live stream: the strength moves by command on the running filter; nothing is rebuilt or removed.
                let current = normRunning ?? have!
                if let want {
                    if normEnabled && current == want { continue }
                    if let steps = Self.dynaudnormCommands(from: current, to: want) {
                        commands = steps + (normEnabled ? [] : [Command(command: "enable", argument: "1")])
                        newNormRunning = want; newNormEnabled = true; normFallback = want
                        continue
                    }
                    changes.graphs[label] = want; newNormRunning = nil; newNormEnabled = true
                } else if normEnabled {
                    if Self.isDynaudnorm(current) { commands = [Command(command: "enable", argument: "0")]; newNormEnabled = false; normFallback = ""; continue }
                    changes.remove.append(label)
                }
                continue
            }
            if let want {
                if force || have != want || bypassed.contains(label) { changes.graphs[label] = want }
            } else if have != nil || (bypassed.contains(label) && !live) {
                // A bypassed leftover of a live stream goes for real once the item is not live.
                changes.remove.append(label)
            }
        }
        // `@mi` held bypassed (live) and wanted again, or `@norm` of a previous run: set() re-enables it.
        var removals: [AudioChainLabel: AudioChainRemoval] = [:]
        do {
            if !changes.isEmpty { removals = try await host.apply(changes, live: live) }
        } catch {
            return false
        }
        guard token == epoch else { return true }
        for (label, graph) in changes.graphs { written[label] = graph; bypassed.remove(label) }
        for label in changes.remove {
            switch removals[label] ?? .removed {
            case .bypassed: written[label] = nil; bypassed.insert(label)
            case .removed, .notPresent: written[label] = nil; bypassed.remove(label)
            }
        }
        if changes.graphs[Self.normalizerLabel] != nil { normRunning = nil; normEnabled = true }
        if changes.remove.contains(Self.normalizerLabel) { normRunning = nil; normEnabled = true }

        if !commands.isEmpty {
            do {
                for step in commands { try await host.command(Self.normalizerLabel, command: step.command, argument: step.argument, target: Self.normalizerFilter) }
                normRunning = newNormRunning ?? normRunning; normEnabled = newNormEnabled
            } catch {
                // The command did not take: replace (or remove) the instance the plain way.
                var fallback = AudioChainChanges()
                if let graph = normFallback, !graph.isEmpty { fallback.graphs[Self.normalizerLabel] = graph } else { fallback.remove.append(Self.normalizerLabel) }
                if let results = try? await host.apply(fallback, live: live) {
                    if let graph = fallback.graphs[Self.normalizerLabel] { written[Self.normalizerLabel] = graph; bypassed.remove(Self.normalizerLabel) }
                    else { written[Self.normalizerLabel] = nil; if results[Self.normalizerLabel] == .bypassed { bypassed.insert(Self.normalizerLabel) } }
                    normRunning = nil; normEnabled = true
                } else { return false }
            }
        }
        return true
    }

    private func writeDelayTerms(plan: AudioEffectPlan?) async {
        let offset = effectiveReading.map { effectiveDeviceOffset(uid: $0.uid) } ?? 0
        let terms = AudioDelayTerms(deviceOffset: offset, filterLatency: plan.map(Self.filterLatency(of:)) ?? 0)
        // Written on every open (local, online and live) and whenever a term changed.
        guard delayForce || terms != delayWritten else { return }
        await host.setDelayTerms(terms)
        delayWritten = terms; delayForce = false
    }

    /// Seconds by which the plan's filters hold the sound back (the term the ledger subtracts); 0 for every recipe there is today.
    static func filterLatency(of plan: AudioEffectPlan) -> Double { plan.delayTerms.reduce(0) { $0 + max(0, $1.seconds) } }

    // MARK: Live strength by command

    static func isDynaudnorm(_ graph: String) -> Bool { graph.hasPrefix("dynaudnorm") }

    /// `dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1` as key/value pairs; nil for anything else.
    static func dynaudnormOptions(_ graph: String) -> [String: String]? {
        guard isDynaudnorm(graph) else { return nil }
        let body = graph.dropFirst("dynaudnorm".count)
        guard body.first == "=" else { return [:] }
        var options: [String: String] = [:]
        for pair in body.dropFirst().split(separator: ":") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            options[String(parts[0])] = String(parts[1])
        }
        return options
    }

    /// The `af-command` steps that move a running `dynaudnorm` from one set of options to another; nil when either side is not one.
    private static func dynaudnormCommands(from old: String, to new: String) -> [Command]? {
        guard let a = dynaudnormOptions(old), let b = dynaudnormOptions(new) else { return nil }
        let names = ["f": "framelen", "g": "gausssize", "p": "peak", "m": "maxgain", "r": "targetrms"]
        var steps: [Command] = []
        for key in b.keys.sorted() {
            guard let name = names[key] else { return nil }
            if a[key] != b[key] { steps.append(Command(command: name, argument: b[key]!)) }
        }
        return steps.isEmpty ? [] : steps
    }

    // MARK: Meter

    /// The meter is read while media plays on the mpv line, the plan has one, and it is not bypassed.
    private var meterShouldRun: Bool {
        let playback = host.playback
        guard playback.hasMedia, playback.isPlaying, playback.engine == .mpv, !host.passthrough, let plan = appliedPlan else { return false }
        return plan.meter && plan.unavailable == nil && written[.mi] != nil && !bypassed.contains(.mi)
    }

    private func scheduleMeter() {
        meterTimer?.cancel(); meterTimer = nil
        guard meterShouldRun else { return }
        let token = epoch
        meterTimer = scheduler.schedule(after: Self.meterInterval) { [weak self] in
            guard let self, self.epoch == token else { return }
            self.meterTimer = nil
            self.enqueue { [self] in await self.readMeter(token: token) }
        }
    }

    private func readMeter(token: UInt64) async {
        guard token == epoch, meterShouldRun else { return }
        let sample = await host.meterSample()
        guard token == epoch else { return }
        if let sample { ingest(sample) }
        scheduleMeter()
    }

    private func ingest(_ sample: AudioMeterSample) {
        let now = scheduler.now
        meterSample = sample
        if sample.shortTerm > Self.silenceFloor { levels.append((now, sample.shortTerm)) }
        levels.removeAll { now - $0.time > Self.spreadWindow }
        var spread: Double?
        if levels.count >= Self.minimumSamplesForSpread, let low = levels.map(\.value).min(), let high = levels.map(\.value).max() { spread = high - low }
        measured = AudioMeasuredLoudness(shortTerm: sample.shortTerm > Self.silenceFloor ? sample.shortTerm : nil, spread: spread)
        publish()
        considerLoudnessReplan(now: now)
    }

    /// A live stream whose level jumps flips the plan between the light and the fast balance. The policy has its own hysteresis (enter and
    /// leave thresholds); on top of that a re-plan is looked at every few seconds and a flip is followed by a dwell, so it cannot flap.
    private func considerLoudnessReplan(now: TimeInterval) {
        guard let plan = appliedPlan, plan.unavailable == nil, appliedInputs?.content.isLive == true else { return }
        if let last = lastLoudnessEvaluation, now - last < Self.loudnessReplanInterval { return }
        let verdict = AudioEffectPolicy.jumpIsLarge(measured, wasLarge: plan.jumpIsLarge)
        guard verdict != plan.jumpIsLarge else { return }
        if let flip = lastLoudnessFlip, now - flip < Self.flipDwell { return }
        lastLoudnessEvaluation = now
        enqueueEvaluate(.loudness)
    }
}

/// A host that also receives per-item content hints (the facts provider is behind it).
@MainActor protocol AudioEffectHintReceiving: AnyObject {
    func noteMediaServerGenres(_ names: [String], media url: URL?)
    func notePosterFacts(_ facts: PosterContentFacts, media url: URL?)
}
