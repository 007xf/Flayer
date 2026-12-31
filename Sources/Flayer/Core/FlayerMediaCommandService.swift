import CoreAudio
import Darwin
import Foundation

/// State and native application for classic 字幕 / 声音 commands.
@MainActor
public final class FlayerMediaCommandService {
    public enum AudioSyncPolicy: String, Codable, Sendable { case perFile, runtime, always }

    public struct Preferences: Codable, Equatable, Sendable {
        public var keepSubtitleSync = false
        public var subtitleFPS: Double?                  // target fps of an active conversion
        public var subtitleOffsetX = 0                   // px, centred text shifted by asymmetric margins
        public var saveTranslation = true
        public var audioSyncPolicy: AudioSyncPolicy = .perFile
        public var savedAudioDelay = 0.0
        public var audioFX: [String] = []                // crystalizer, denoise, reverb, voice
        public var audioFXEnabled = true
        public var controlsSystemVolume = false
        public var downmixNormalize = false
        public var customEqualizers: [String: [Double]] = [:]
        public var activeEqualizer: String?
        // Optional so stored preferences written before these keys existed still decode.
        public var assAnimations: Bool?                  // nil = on (ASS/SSA tags and animations rendered)
        public var secondaryASSStyles: Bool?             // nil = off (secondary subtitle drawn as plain text)
        public init() {}
    }

    nonisolated public static let audioFXOrder = ["crystalizer", "denoise", "reverb", "voice"]
    static let defaultsKey = "flayer.media.commands.v1"

    public private(set) var preferences: Preferences
    private weak var coordinator: PlaybackCoordinator?
    private let defaults: UserDefaults
    private var centerRemovalPreviousChannels: AdvancedAudioChannels?
    /// Only set if an unexpected concurrent replacement could not be rolled
    /// back safely. Never delete a file whose identity is unknown to this job.
    public private(set) var preservedSubtitleRecoveryDirectory: URL?

    public init(coordinator: PlaybackCoordinator, defaults: UserDefaults = .standard) {
        self.coordinator = coordinator
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey), let stored = try? JSONDecoder().decode(Preferences.self, from: data) {
            preferences = stored
        } else {
            preferences = Preferences()
        }
        if preferences.audioSyncPolicy == .runtime { preferences.savedAudioDelay = 0 }
    }

    /// The sound modes: smart selection by device and content, the loudness meter and the delay ledger. Inert until the preferences
    /// store attaches settings, like the picture-effect controller.
    lazy var audioEffects: AudioEffectController = {
        let store = AudioDeviceMemoryStore(defaults: defaults)
        let host = CoordinatorAudioEffectHost(coordinator: coordinator, defaults: defaults)
        return AudioEffectController(host: host, monitor: AudioDeviceMonitor(source: CoreAudioDeviceSource(), settleTime: AudioDeviceSwitchNotice.settleSeconds),
                                     memory: store, scheduler: LiveAudioEffectScheduler(), surround: LaunchSurroundProvider())
    }()

    private var services: CommandMPVServices? { coordinator?.commandRuntime?.mpvServices }

    func update(_ change: (inout Preferences) -> Void) {
        change(&preferences)
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    // MARK: Per-file

    /// Sync values a newly opened file starts with; applied by the coordinator before playback
    /// starts so they can never overwrite a change the user makes right after opening.
    public func delaysForNewFile() -> (subtitle: Double?, audio: Double?, resetSpeed: Bool) {
        if !preferences.keepSubtitleSync, preferences.subtitleFPS != nil { update { $0.subtitleFPS = nil } }
        return (preferences.keepSubtitleSync ? nil : 0,
                preferences.audioSyncPolicy == .perFile ? 0 : preferences.savedAudioDelay,
                !preferences.keepSubtitleSync)
    }

    /// The user's part of the audio delay a new file starts with by the sync policy (for a live open, which keeps its subtitle timing).
    public func audioDelayForNewFile() -> Double {
        preferences.audioSyncPolicy == .perFile ? 0 : preferences.savedAudioDelay
    }

    public func mediaDidOpen() async {
        if preferences.keepSubtitleSync, let fps = preferences.subtitleFPS { try? await applySubtitleFPS(fps) }
        try? await applyAudioFX()
        try? await services?.set("audio-normalize-downmix", flag: preferences.downmixNormalize)
        if preferences.subtitleOffsetX != 0 { try? await applySubtitleOffset() }
        try? await applyASSOverride()
        await audioEffects.fileDidOpen()
    }

    /// Remembers the audio delay for the next file when the policy keeps it.
    public func audioDelayChanged(_ seconds: Double) {
        guard preferences.audioSyncPolicy != .perFile else { return }
        update { $0.savedAudioDelay = seconds }
    }

    // MARK: Subtitles

    /// Opaque identity captured synchronously when an overwrite is confirmed.
    public struct SubtitleReplacement {
        fileprivate let destination: URL
        fileprivate let identity: SubtitleTargetIdentity
    }

    public func confirmSubtitleReplacement(_ destination: URL) throws -> SubtitleReplacement {
        .init(destination: destination, identity: try SubtitleTargetIdentity(destination))
    }

    /// `sub-speed` multiplies event timestamps: subtitles timed for the video's rate (`V`)
    /// re-timed to `target` use V / target.
    nonisolated public static func subtitleSpeed(videoFPS: Double?, target: Double) -> Double? {
        guard let videoFPS, videoFPS.isFinite, videoFPS > 0, target.isFinite, target > 0 else { return nil }
        let speed = videoFPS / target
        return (0.1...10).contains(speed) ? speed : nil
    }

    public func applySubtitleFPS(_ target: Double?) async throws {
        guard let services else { return }
        if let target, let speed = Self.subtitleSpeed(videoFPS: coordinator?.model.media?.framesPerSecond, target: target) {
            try await services.set("sub-speed", number: speed)
            update { $0.subtitleFPS = target }
        } else {
            try await services.set("sub-speed", number: 1)
            update { $0.subtitleFPS = nil }
        }
    }

    /// Writes the composed sub-ass-override (animations switch + style override) for the
    /// primary and the secondary subtitle. Without an mpv core the values are written when one starts.
    public func applyASSOverride() async throws {
        guard let services, services.isAvailable, let c = coordinator else { return }
        let modes = c.assOverrideModes(overrideASS: c.model.subtitleStyle.overrideASS)
        try await services.set("sub-ass-override", modes.primary)
        try await services.set("secondary-sub-ass-override", modes.secondary)
    }

    public func applySubtitleOffset() async throws {
        guard let services else { return }
        let x = preferences.subtitleOffsetX
        let left = max(0, 20 + x), right = max(0, 20 - x)
        try await services.set("sub-ass-style-overrides", x == 0 ? "" : "MarginL=\(left),MarginR=\(right)")
    }

    /// Current subtitle line as plain text.
    public func currentSubtitleText() async -> String? {
        guard let text = await services?.string("sub-text"), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Exports the selected subtitle with the active delay/speed baked in.
    public func saveSubtitle(to destination: URL, bakeSync: Bool, replacement: SubtitleReplacement? = nil,
                             validateCommit: (() throws -> Void)? = nil) async throws -> URL {
        guard let c = coordinator else { throw FlayerError(category: .internalError, message: FL("播放器已关闭")) }
        let generation = c.generation, selected = c.model.selectedTracks[.subtitle]
        try Task.checkCancellation(); try validateCommit?()
        let speed = await services?.double("sub-speed") ?? 1
        try Task.checkCancellation(); try validateCommit?()
        guard c.generation == generation, c.model.selectedTracks[.subtitle] == selected else { throw CancellationError() }
        let adjustment = bakeSync ? SubtitleTimingAdjustment(scale: speed, offset: c.model.subtitleDelay) : SubtitleTimingAdjustment()
        if let replacement {
            guard !bakeSync else { throw subtitlePublicationError(FL("同步写入请使用新的字幕文件")) }
            guard replacement.destination.standardizedFileURL == destination.standardizedFileURL else { throw subtitlePublicationError(FL("确认的目标与保存位置不同")) }
            return try await replaceSubtitle(to: destination, adjustment: adjustment, confirmed: replacement.identity, validateCommit: validateCommit)
        }
        try validateCommit?()
        let output = try await c.subtitleEditing.exportTiming(adjustment: adjustment, destination: destination, loadResult: bakeSync)
        if bakeSync {
            c.setSubtitleDelay(0)
            try? await services?.set("sub-speed", number: 1)
            update { $0.subtitleFPS = nil }
        }
        if preferences.saveTranslation { try? saveTranslationBeside(output, generation: generation) }
        return output
    }

    private func replaceSubtitle(to destination: URL, adjustment: SubtitleTimingAdjustment,
                                 confirmed original: SubtitleTargetIdentity,
                                 validateCommit: (() throws -> Void)?) async throws -> URL {
        guard let c = coordinator, let core = c.mpv, let selected = c.model.selectedTracks[.subtitle], destination.isFileURL else {
            throw subtitlePublicationError(FL("请先选择一条本地文本字幕"))
        }
        let generation = c.generation
        let native = try await core.propertySnapshot(["sid"])
        let source = try await c.exportSubtitleTrack(selected)
        try validateCommit?()
        guard source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL,
              c.originalSource?.url.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL,
              source.pathExtension.lowercased() == destination.pathExtension.lowercased() else {
            throw subtitlePublicationError(FL("请选择同格式的新目标，不能覆盖字幕源或媒体"))
        }
        let directory = destination.deletingLastPathComponent().appendingPathComponent(".Flayer-SubtitleReplace-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var preserve = false
        defer {
            if preserve { preservedSubtitleRecoveryDirectory = directory }
            else { try? FileManager.default.removeItem(at: directory) }
        }
        let staging = directory.appendingPathComponent("validated." + destination.pathExtension)
        var relocated = false
        defer { if !relocated { c.subtitleEditing.didAbandonStagedOutput(staging) } }
        try await c.subtitleEditing.exportTiming(adjustment: adjustment, destination: staging, loadResult: false)
        let current = try await core.propertySnapshot(["sid"])
        try Task.checkCancellation(); try validateCommit?()
        guard c.generation == generation, c.model.selectedTracks[.subtitle] == selected,
              current.generation == native.generation, current.values["sid"] == native.values["sid"],
              c.subtitleEditing.lastPublishedURL == staging else { throw CancellationError() }
        guard original.matches(try SubtitleTargetIdentity(destination), includingChangeTime: true) else {
            throw subtitlePublicationError(FL("目标文件在转换期间发生变化，未执行替换"))
        }
        let published = try SubtitleTargetIdentity(staging)
        preserve = true
        do { try Self.exchange(staging, destination) }
        catch { preserve = false; throw error }
        // An origin change in the tiny interval between the identity check and
        // atomic exchange must never lead to deleting that unexpected file.
        if !original.matches(try SubtitleTargetIdentity(staging), includingChangeTime: false) {
            if published.matches(try SubtitleTargetIdentity(destination), includingChangeTime: false) {
                try Self.exchange(staging, destination)
                if published.matches(try SubtitleTargetIdentity(staging), includingChangeTime: false) { preserve = false }
            }
            throw subtitlePublicationError(FL("目标发生并发变化，未确认替换；已有内容已保留"))
        }
        preserve = false
        c.subtitleEditing.didRelocatePublishedOutput(from: staging, to: destination)
        relocated = true
        if preferences.saveTranslation { try? saveTranslationBeside(destination, generation: generation) }
        return destination
    }

    fileprivate struct SubtitleTargetIdentity {
        let attributes: stat
        init(_ url: URL) throws {
            var value = stat()
            guard url.isFileURL, !url.path.contains("\0"), lstat(url.path, &value) == 0,
                  value.st_mode & S_IFMT == S_IFREG else {
                throw FlayerError(category: .unsupportedFormat, message: FL("替换目标必须是普通文件，不能是链接或设备"))
            }
            attributes = value
        }
        func matches(_ other: Self, includingChangeTime: Bool) -> Bool {
            let a = attributes, b = other.attributes
            return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
                a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
                (!includingChangeTime || (a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec))
        }
    }

    private static func exchange(_ a: URL, _ b: URL) throws {
        let status = a.withUnsafeFileSystemRepresentation { first in
            b.withUnsafeFileSystemRepresentation { second in renamex_np(first!, second!, UInt32(RENAME_SWAP)) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func subtitlePublicationError(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }

    private func saveTranslationBeside(_ subtitle: URL, generation: UInt64) throws {
        guard let coordinator, coordinator.item.generation == generation,
              let job = coordinator.translationService.currentItemJobs.last, case .finished(let translated) = job.state,
              FileManager.default.fileExists(atPath: translated.path) else { return }
        let target = subtitle.deletingPathExtension().appendingPathExtension(job.targetLanguage).appendingPathExtension(translated.pathExtension)
        guard !FileManager.default.fileExists(atPath: target.path) else { return }
        try FileManager.default.copyItem(at: translated, to: target)
    }

    public func suggestedSubtitleURL(nextToVideo: Bool) async -> URL? {
        guard let c = coordinator, let media = c.model.media?.sourceURL, media.isFileURL else { return nil }
        let ext = (try? await c.subtitleEditing.suggestedFileExtension()) ?? "srt"
        let base = media.deletingPathExtension()
        var candidate = base.appendingPathExtension(ext)
        if !nextToVideo || FileManager.default.fileExists(atPath: candidate.path) {
            candidate = base.appendingPathExtension("flayer").appendingPathExtension(ext)
            var index = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = base.appendingPathExtension("flayer\(index)").appendingPathExtension(ext); index += 1
            }
        }
        return candidate
    }

    // MARK: Audio processing

    /// Voice emphasis built from an equaliser and a gentle compressor (lowers a band around 150 Hz and raises
    /// 1 and 2.8 kHz). Unlike `dialoguenhance` it keeps the channel layout (that filter turns 5.1 or even
    /// stereo into 3.0) and adds no content shift (+32 ms, which mpv does not compensate); it works on every
    /// layout, live included.
    nonisolated static let voiceFragment = "volume=-3.5dB,equalizer=f=150:t=o:w=1.5:g=-2,equalizer=f=1000:t=o:w=1:g=1.5,"
        + "equalizer=f=2800:t=o:w=1:g=3,acompressor=threshold=0.1:ratio=1.8:attack=15:release=200:knee=4:makeup=1.2"

    nonisolated public static func audioFXFragment(_ effects: [String]) -> String? {
        let parts = audioFXOrder.filter(effects.contains).map { name -> String in
            switch name {
            case "crystalizer": return "crystalizer=i=2"
            case "denoise": return "afftdn=nr=12:nf=-40"
            case "reverb": return "aecho=0.8:0.85:40|70:0.25|0.18"
            default: return voiceFragment
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
    }

    public func applyAudioFX() async throws {
        guard let services, services.isAvailable else { return }
        let fragment = preferences.audioFXEnabled ? Self.audioFXFragment(preferences.audioFX) : nil
        try await services.setAudioFilter("60-audio-fx", fragment)
    }

    public func setChannels(_ channels: AdvancedAudioChannels) async throws {
        guard let media = coordinator?.advancedMedia else { return }
        var audio = media.audio
        audio.channels = audio.channels == channels && channels != .stereo ? .automatic : channels
        try await media.applyAudio(audio)
    }

    public func toggleVoiceRemoval() async throws {
        guard let media = coordinator?.advancedMedia else { return }
        var audio = media.audio
        let enabling = !audio.cancelCenter
        let previous = audio.channels
        audio.cancelCenter.toggle()
        if enabling, !audio.channels.isExplicitStereo { audio.channels = .stereo }
        if !enabling, let original = centerRemovalPreviousChannels, audio.channels == .stereo { audio.channels = original }
        try await media.applyAudio(audio)
        centerRemovalPreviousChannels = enabling && !previous.isExplicitStereo ? previous : nil
    }

    // MARK: Equalizer presets

    public var equalizerPresetNames: [String] {
        AudioEqualizerPresets.names.filter { $0 != "custom" } + preferences.customEqualizers.keys.sorted()
    }

    public func applyEqualizer(named name: String) {
        guard let c = coordinator else { return }
        let gains = preferences.customEqualizers[name] ?? AudioEqualizerPresets.bands(for: name).map(Double.init)
        guard [10, 20].contains(gains.count) else { return }
        var audio = c.currentAudioSettings
        audio.equalizerEnabled = true
        audio.equalizerGains = gains
        c.setAudioSettings(audio)
        update { $0.activeEqualizer = name }
    }

    public func cycleEqualizer() -> String? {
        let names = equalizerPresetNames
        guard !names.isEmpty else { return nil }
        let index = preferences.activeEqualizer.flatMap { names.firstIndex(of: $0) }.map { ($0 + 1) % names.count } ?? 0
        applyEqualizer(named: names[index])
        return names[index]
    }

    /// The preset 保存 writes: the active custom preset, otherwise the default custom one.
    public var equalizerSaveTarget: String {
        preferences.activeEqualizer.flatMap { preferences.customEqualizers[$0] != nil ? $0 : nil } ?? Self.defaultCustomEqualizer
    }

    public func saveEqualizer(named name: String) {
        guard let gains = coordinator?.currentAudioSettings.equalizerGains else { return }
        update { $0.customEqualizers[name] = gains; $0.activeEqualizer = name }
    }

    public func deleteActiveEqualizer() -> Bool {
        guard let name = preferences.activeEqualizer, preferences.customEqualizers[name] != nil else { return false }
        update { $0.customEqualizers[name] = nil; $0.activeEqualizer = nil }
        return true
    }

    public func resetEqualizer() {
        guard let c = coordinator else { return }
        var audio = c.currentAudioSettings
        audio.equalizerGains = Array(repeating: 0, count: audio.equalizerGains.count)
        c.setAudioSettings(audio)
        update { $0.activeEqualizer = "flat" }
    }

    /// Stored key of the preset 保存 creates from a built-in one. It is fixed so the saved
    /// presets do not depend on the interface language; only its title is translated.
    nonisolated public static let defaultCustomEqualizer = "自定义"  // l10n-ignore

    nonisolated public static func equalizerTitle(_ name: String) -> String {
        ["flat": FL("平直"), "rock": FL("摇滚"), "pop": FL("流行"), "classical": FL("古典"), "jazz": FL("爵士"), "vocal": FL("人声"),
         defaultCustomEqualizer: FL("自定义")][name] ?? name
    }

    /// Why `name` cannot be a new preset, or nil. Ignoring case and surrounding spaces, it must
    /// differ from every preset's stored name and its title in each interface language (the
    /// language can change on relaunch), including the default custom preset 保存 may create later.
    nonisolated public static func equalizerNameConflict(_ name: String, existing names: [String]) -> String? {
        func folded(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let taken = (names + [defaultCustomEqualizer]).flatMap { stored in
            [stored] + FlayerL10n.Language.allCases.map { language in FlayerL10n.$override.withValue(language) { equalizerTitle(stored) } }
        }
        return Set(taken.map(folded)).contains(folded(name)) ? FL("已有同名预置") : nil
    }
}

/// Default-output-device volume and mute through CoreAudio (系统主音量).
public enum FlayerSystemVolume {
    private static func defaultDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != 0 else { return nil }
        return device
    }

    private static func elements(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> [UInt32] {
        // Prefer the main element; fall back to the first two channels for devices without one.
        var main = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(device, &main) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { channel in
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: channel)
            return AudioObjectHasProperty(device, &address)
        }
    }

    public static var volume: Float? {
        guard let device = defaultDevice(), let element = elements(device, kAudioDevicePropertyVolumeScalar).first else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    @discardableResult
    public static func setVolume(_ value: Float) -> Bool {
        guard let device = defaultDevice() else { return false }
        var ok = false
        for element in elements(device, kAudioDevicePropertyVolumeScalar) {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            var settable = DarwinBoolean(false)
            guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue else { continue }
            var scalar = Float32(min(max(value, 0), 1))
            ok = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &scalar) == noErr || ok
        }
        return ok
    }

    public static var isMuted: Bool? {
        guard let device = defaultDevice(), let element = elements(device, kAudioDevicePropertyMute).first else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    @discardableResult
    public static func setMuted(_ muted: Bool) -> Bool {
        guard let device = defaultDevice(), let element = elements(device, kAudioDevicePropertyMute).first else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        var value = UInt32(muted ? 1 : 0)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}
