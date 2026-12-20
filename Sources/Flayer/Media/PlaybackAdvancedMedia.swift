import AppKit
import CoreGraphics
import Foundation

public struct AdvancedCropRect: Equatable, Codable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
}

public struct AdvancedVideoGeometry: Equatable, Codable, Sendable {
    /// Source pixels before sample-aspect stretch and display rotation.
    public var crop: AdvancedCropRect?
    public var scaleX = 1.0
    public var scaleY = 1.0
    /// Fractions of the scaled video dimensions, matching mpv's pan semantics.
    public var panX = 0.0
    public var panY = 0.0
    public init() {}
}

public enum AdvancedDeinterlaceMode: String, Codable, Sendable, CaseIterable {
    case off = "no", on = "yes", automatic = "auto"
}

public enum AdvancedTemporalScaler: String, Codable, Sendable, CaseIterable {
    case oversample, linear, mitchell
}

public struct AdvancedInterpolationSettings: Equatable, Codable, Sendable {
    public var enabled = false
    public var scaler: AdvancedTemporalScaler = .oversample
    /// nil lets mpv use the display's observed refresh rate.
    public var displayFPSOverride: Double?
    public init() {}
}

public enum AdvancedToneMapping: String, Codable, Sendable, CaseIterable {
    case automatic = "auto", clip, mobius, reinhard, hable, bt2390 = "bt.2390"
}
public enum AdvancedTargetPrimaries: String, Codable, Sendable, CaseIterable {
    case automatic = "auto", bt709 = "bt.709", bt2020 = "bt.2020", displayP3 = "display-p3"
}
public enum AdvancedTargetTransfer: String, Codable, Sendable, CaseIterable {
    case automatic = "auto", bt1886 = "bt.1886", srgb, linear, pq
}
public struct AdvancedColorSettings: Equatable, Codable, Sendable {
    public var iccProfile: URL?
    public var toneMapping: AdvancedToneMapping = .automatic
    public var targetPrimaries: AdvancedTargetPrimaries = .automatic
    public var targetTransfer: AdvancedTargetTransfer = .automatic
    public var targetPeakNits: Double?
    public var computeHDRPeak = false
    public init() {}
}

public enum AdvancedAudioChannels: String, Codable, Sendable, CaseIterable {
    case automatic, mono, stereo, leftToBoth, rightToBoth, swapStereo
    case surround51, surround71
    var nativeLayout: String {
        switch self {
        case .automatic: return "auto-safe"
        case .mono: return "mono"
        case .stereo, .leftToBoth, .rightToBoth, .swapStereo: return "stereo"
        case .surround51: return "5.1"
        case .surround71: return "7.1"
        }
    }
    var isExplicitStereo: Bool { [.stereo, .leftToBoth, .rightToBoth, .swapStereo].contains(self) }
}
public enum AdvancedReplayGain: String, Codable, Sendable { case off = "no", track, album }
public struct AdvancedAudioEcho: Equatable, Codable, Sendable {
    public var delayMilliseconds = 100.0
    public var decay = 0.35
    public init() {}
}
public struct AdvancedAudioCompressor: Equatable, Codable, Sendable {
    public var thresholdDB = -18.0
    public var ratio = 4.0
    public var makeupDB = 0.0
    public init() {}
}
public struct AdvancedAudioProcessingSettings: Equatable, Codable, Sendable {
    public var channels: AdvancedAudioChannels = .automatic
    public var sampleRate: Int?
    public var balance = 0.0
    public var stereoWidth = 1.0
    /// Center cancellation is a stereo L-R operation, not AI source separation.
    public var cancelCenter = false
    public var bassDB = 0.0
    public var trebleDB = 0.0
    public var echo: AdvancedAudioEcho?
    public var compressor: AdvancedAudioCompressor?
    public var softClip = false
    public var replayGain: AdvancedReplayGain = .off
    public var replayGainPreampDB = 0.0
    public init() {}
}

public enum AdvancedEnginePreference: String, Codable, Sendable {
    case automatic, mpv, avfoundation
    var engine: FlayerEngineKind? { switch self { case .automatic: return nil; case .mpv: return .mpv; case .avfoundation: return .avfoundation } }
}

public struct AdvancedMediaCapability: Equatable, Sendable {
    public let supported: Bool
    public let reason: String?
}
public struct AdvancedMediaCapabilities: Equatable, Sendable {
    public let geometry: AdvancedMediaCapability
    public let deinterlace: AdvancedMediaCapability
    public let interpolation: AdvancedMediaCapability
    public let color: AdvancedMediaCapability
    public let audioProcessing: AdvancedMediaCapability
}

public struct AdvancedMediaNativeState: Sendable {
    public let controllerGeneration: UInt64
    public let nativeGeneration: UInt64
    public let geometry: AdvancedVideoGeometry
    public let deinterlace: AdvancedDeinterlaceMode?
    public let deinterlaceActive: Bool?
    public let sourceInterlaced: Bool?
    public let interpolationEnabled: Bool
    public let displaySyncActive: Bool?
    public let temporalScaler: String?
    public let displayFPS: Double?
    public let toneMapping: String?
    public let targetPrimaries: String?
    public let targetTransfer: String?
    public let targetPeak: String?
    public let iccProfileConfigured: Bool
    public let audioLayout: String?
    public let audioOutputChannels: Int?
    public let audioOutputSampleRate: Int?
    public let audioFilterNames: [String]
}

/// Additional typed processing APIs without changing FlayerContract v1.
/// State is committed only after native writes/readback. Each domain is guarded
/// by media generation and operation revision; a cancelled operation cannot
/// mutate a newly opened source or roll back a newer request.
@MainActor
public final class PlaybackAdvancedMedia {
    public weak var controller: PlaybackCoordinator?
    public private(set) var geometry = AdvancedVideoGeometry()
    public private(set) var deinterlace: AdvancedDeinterlaceMode = .off
    public private(set) var interpolation = AdvancedInterpolationSettings()
    public private(set) var color = AdvancedColorSettings()
    /// Colour settings of the transaction in flight; an EDR rewrite that supersedes it applies these instead of `color`.
    private var pendingColor: (revision: UInt64, settings: AdvancedColorSettings)?
    /// The colour settings last asked for: those of the transaction in flight, otherwise the committed ones.
    public var requestedColor: AdvancedColorSettings {
        pendingColor.flatMap { revisions[.color] == $0.revision ? $0.settings : nil } ?? color
    }
    public private(set) var audio = AdvancedAudioProcessingSettings()
    public private(set) var nativeState: AdvancedMediaNativeState?
    /// 画质预设 last written at runtime; nil while the backend still runs its init preset.
    public private(set) var qualityPreset: MPVVideoQualityPreset?
    private enum Domain: String, Hashable { case geometry, deinterlace, interpolation, color, audio, engine, quality }
    private var configured = Set<Domain>()
    private var revisions: [Domain: UInt64] = [:]
    private var fences: [Domain: MPVPropertyTransactionFence] = [:]
    private let transactionNamespace = UUID().uuidString
    private var engineIntentRevision: UInt64 = 0
    private struct Operation {
        let controller: PlaybackCoordinator
        let core: MPVBackend
        let mediaGeneration: UInt64
        let domain: Domain
        let revision: UInt64
        let fence: MPVPropertyTransactionFence
    }
    public init(controller: PlaybackCoordinator) { self.controller = controller }

    public var enginePreference: AdvancedEnginePreference {
        switch controller?.configuration.defaultEngine { case .mpv: return .mpv; case .avfoundation: return .avfoundation; case nil: return .automatic }
    }
    public var capabilities: AdvancedMediaCapabilities {
        let mpv = controller?.model.engine == .mpv && controller?.mpv != nil
        let gpu = mpv && controller?.configuration.softwareRendering == false
        let reason = FL("该处理需要 mpv OpenGL 内核")
        let video = controller?.model.media?.width ?? 0 > 0
        let audioAllowed = mpv && controller?.currentAudioSettings.passthrough != true
        return .init(geometry: .init(supported: gpu && video, reason: gpu && video ? nil : reason),
                     deinterlace: .init(supported: mpv && video, reason: mpv && video ? nil : FL("该处理需要已加载的 mpv 视频")),
                     interpolation: .init(supported: gpu && video && audioAllowed, reason: gpu && video && audioAllowed ? nil : FL("插帧需要 mpv OpenGL，且不兼容音频直通")),
                     color: .init(supported: gpu && video, reason: gpu && video ? nil : reason),
                     audioProcessing: .init(supported: audioAllowed, reason: audioAllowed ? nil : FL("DSP需要mpv解码PCM，不能与压缩音频直通同时启用")))
    }

    public func cancel() {
        for fence in fences.values { fence.cancel() }
        fences.removeAll()
        for domain in [Domain.geometry, .deinterlace, .interpolation, .color, .audio, .engine, .quality] { revisions[domain, default: 0] &+= 1 }
    }

    public func applyGeometry(_ settings: AdvancedVideoGeometry) async throws {
        let operation = try begin(.geometry, gpu: true)
        defer { finish(operation) }
        let source = try await operation.core.propertySnapshot(["width", "height"])
        try check(operation)
        try Self.validateGeometry(settings, width: Int(source.values["width"]?.double ?? 0), height: Int(source.values["height"]?.double ?? 0))
        try await transact(operation, nativeGeneration: source.generation, changes: [
            .flag("keepaspect", true), .string("video-crop", Self.cropString(settings.crop)),
            .number("video-scale-x", settings.scaleX), .number("video-scale-y", settings.scaleY),
            .number("video-pan-x", settings.panX), .number("video-pan-y", settings.panY)
        ])
        try check(operation); geometry = settings
    }

    public func nativeDeinterlaceMode(base: Bool) -> AdvancedDeinterlaceMode {
        configured.contains(.deinterlace) ? deinterlace : (base ? .on : .off)
    }
    public func adoptLegacyDeinterlace(_ enabled: Bool) {
        fences[.deinterlace]?.cancel(); revisions[.deinterlace, default: 0] &+= 1
        configured.remove(.deinterlace); deinterlace = enabled ? .on : .off
    }
    public func applyDeinterlace(_ mode: AdvancedDeinterlaceMode) async throws {
        let operation = try begin(.deinterlace)
        defer { finish(operation) }
        var changes: [MPVPropertyMutation] = []
        if !operation.controller.configuration.softwareRendering {
            changes.append(.string("hwdec", operation.controller.mpvHWDec(deinterlace: mode)))
        }
        changes.append(.string("deinterlace", mode.rawValue))
        let native = try await operation.core.propertySnapshot([])
        try check(operation)
        try await transact(operation, nativeGeneration: native.generation, changes: changes)
        try check(operation); deinterlace = mode
    }

    public func applyInterpolation(_ settings: AdvancedInterpolationSettings) async throws {
        let operation = try begin(.interpolation, gpu: true)
        defer { finish(operation) }
        guard !operation.controller.currentAudioSettings.passthrough else { throw unsupported(FL("音频直通模式不能使用显示重采样插帧")) }
        guard settings.displayFPSOverride.map({ $0.isFinite && (20...240).contains($0) }) ?? true else { throw invalid(FL("显示刷新率无效")) }
        let native = try await operation.core.propertySnapshot([])
        try check(operation)
        try await transact(operation, nativeGeneration: native.generation, changes: [
            .string("video-sync", settings.enabled ? "display-resample" : "audio"),
            .string("tscale", settings.scaler.rawValue),
            .number("display-fps-override", settings.displayFPSOverride ?? 0),
            .flag("interpolation", settings.enabled)
        ])
        try check(operation); interpolation = settings
    }

    public func applyColor(_ settings: AdvancedColorSettings) async throws {
        let operation = try begin(.color, gpu: true)
        defer { finish(operation) }
        guard !settings.computeHDRPeak else { throw unsupported(FL("macOS OpenGL 4.1 不支持 HDR 计算着色器峰值检测")) }
        if let profile = settings.iccProfile { try Self.validateICCProfile(profile) }
        guard settings.targetPeakNits.map({ $0.isFinite && (50...10000).contains($0) }) ?? true else { throw invalid(FL("目标亮度需要50至10000nit")) }
        pendingColor = (operation.revision, settings)
        defer { if pendingColor?.revision == operation.revision { pendingColor = nil } }
        let native = try await operation.core.propertySnapshot([])
        try check(operation)
        // EDR output owns the target transfer; the user's values apply everywhere else.
        let output = operation.controller.mpvHDROutput
        let layer = MPVHDROutputPlan.layerOutput(output: output, sourceTransfer: operation.controller.mpvSourceTransfer, user: settings)
        try await transact(operation, nativeGeneration: native.generation,
                           changes: MPVHDROutputPlan.mutations(output: output, layer: layer, user: settings))
        try check(operation); color = settings
        operation.controller.didWriteMPVColorTargets(edr: output == .mpvEDR ? layer : nil)
    }

    /// 画质预设 while mpv runs: rewrites the scaler keys in one transaction.
    public func applyQualityPreset(_ preset: MPVVideoQualityPreset) async throws {
        let operation = try begin(.quality, gpu: true)
        defer { finish(operation) }
        let native = try await operation.core.propertySnapshot([])
        try check(operation)
        try await transact(operation, nativeGeneration: native.generation, changes: preset.mutations)
        try check(operation); qualityPreset = preset
    }

    public static func validateICCProfile(_ profile: URL) throws {
        let limit = 16 * 1024 * 1024
        guard profile.isFileURL, !profile.path.contains("\0"),
              let values = try? profile.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let size = values.fileSize, (128...limit).contains(size) else { throw invalid(FL("ICC配置文件类型或大小无效")) }
        let handle = try FileHandle(forReadingFrom: profile)
        defer { try? handle.close() }
        var bytes = Data()
        while bytes.count <= limit {
            try Task.checkCancellation()
            let part = try handle.read(upToCount: min(256 * 1024, limit + 1 - bytes.count)) ?? Data()
            if part.isEmpty { break }
            bytes.append(part)
        }
        guard bytes.count <= limit, bytes.count >= 128,
              let space = CGColorSpace(iccData: bytes as CFData), space.model == .rgb else { throw invalid(FL("需要有效的RGB显示器ICC配置文件")) }
    }

    /// After the legacy 音量标准化 toggle has migrated into the audio-effect loudness choice, the base graph never carries its own normaliser.
    func loudnessOwned(_ base: FlayerAudioSettings) -> FlayerAudioSettings {
        guard controller?.legacyNormalizerSuppressed == true, base.normalize else { return base }
        var owned = base; owned.normalize = false
        return owned
    }

    public func composedAudioFilters(base given: FlayerAudioSettings) throws -> String {
        try composedAudioFilters(base: given, chain: controller?.audioChain ?? AudioFilterChain(), auxiliary: controller?.auxiliaryAudioFilters ?? [:])
    }

    func composedAudioFilters(base given: FlayerAudioSettings, chain proposed: AudioFilterChain,
                              auxiliary: [String: String]) throws -> String {
        let base = loudnessOwned(given)
        // The audio-effect controller's instances never stand in the way of passthrough: they are not DSP the user switched on, and the
        // controller drops them when it learns of the setting. With passthrough the value written is the base graph alone.
        let chain = base.passthrough ? AudioFilterChain() : proposed
        guard !base.passthrough || (audio == AdvancedAudioProcessingSettings() && !interpolation.enabled && !base.equalizerEnabled && !base.normalize) else {
            throw unsupported(FL("请先关闭DSP、重采样和插帧，再启用压缩音频直通"))
        }
        // The base graph of the existing producers, unchanged, then the labelled instances in chain order.
        return chain.render(base: PlaybackCoordinator.composeFilters(try Self.audioFilters(audio, base: base), extra: auxiliary))
    }

    public func applyAudio(_ settings: AdvancedAudioProcessingSettings) async throws {
        let operation = try begin(.audio)
        defer { finish(operation) }
        let base = loudnessOwned(operation.controller.currentAudioSettings)
        guard !base.passthrough else { throw unsupported(FL("压缩音频直通时无法进行PCM声道转换或DSP")) }
        // Composed inside the gate, after the native snapshot: a slot or instance set while this waits is included.
        try await operation.controller.audioFilterGate.run {
            let native = try await operation.core.propertySnapshot([])
            try check(operation)
            let extra = operation.controller.auxiliaryAudioFilters
            let chain = operation.controller.audioChain
            let filters = chain.render(base: PlaybackCoordinator.composeFilters(try Self.audioFilters(settings, base: base), extra: extra))
            let oldFilters = chain.render(base: PlaybackCoordinator.composeFilters(try Self.audioFilters(audio, base: base), extra: extra))
            try await transact(operation, nativeGeneration: native.generation, changes: [
                .string("audio-channels", settings.channels.nativeLayout),
                .string("audio-samplerate", String(settings.sampleRate ?? 0)),
                .string("replaygain", settings.replayGain.rawValue),
                .number("replaygain-preamp", settings.replayGainPreampDB),
                .flag("replaygain-clip", true), .string("af", filters)
            ], fallback: ["af": .string("af", oldFilters)])
        }
        try check(operation); audio = settings
        // The write above replaced `audio-channels` with the user's layout: the audio-effect controller writes its own request again.
        operation.controller.commandRuntime?.mediaService?.audioEffects.advancedAudioDidApply()
    }

    public func selectEnginePreference(_ preference: AdvancedEnginePreference, reopenCurrent: Bool = true) async throws {
        guard let c = controller else { throw unsupported(FL("播放器已经关闭")) }
        try Task.checkCancellation()
        engineIntentRevision &+= 1
        let intent = engineIntentRevision
        fences[.engine]?.cancel(); revisions[.engine, default: 0] &+= 1
        c.configuration.defaultEngine = preference.engine
        guard reopenCurrent, let source = c.originalSource else { return }
        let playing = c.wantsPauseControl
        let position = c.model.live == nil ? c.vodSourceSeconds(atPlayerTime: c.model.position) : nil
        let rate = c.model.rate, volume = c.model.volume, muted = c.model.isMuted
        let openedGeneration = c.generation &+ 1
        try await c.open(.init(source: .url(source.url), autoplay: playing, startTime: position, enginePreference: preference.engine))
        try Task.checkCancellation()
        guard engineIntentRevision == intent, c.generation == openedGeneration else { throw CancellationError() }
        if c.model.engine == .mpv {
            // Begin after open: open() intentionally cancels all old processing
            // operations, including the request that initiated this reopen.
            let operation = try begin(.engine)
            defer { finish(operation) }
            let native = try await operation.core.propertySnapshot([])
            try check(operation)
            guard engineIntentRevision == intent else { throw CancellationError() }
            try await transact(operation, nativeGeneration: native.generation, changes: [
                .number("speed", rate), .number("volume", volume * 100), .flag("mute", muted)
            ])
            try check(operation)
        } else {
            guard engineIntentRevision == intent, c.generation == openedGeneration else { throw CancellationError() }
            c.avEngine.setRate(Float(rate)); c.avEngine.volume = Float(min(1, volume)); c.avEngine.muted = muted
        }
    }

    /// Call after the new mpv source is ready. Invalid per-source crop/profile
    /// preferences are dropped explicitly and returned as user-facing notices.
    @discardableResult public func reapplyAfterOpen() async throws -> [String] {
        guard let c = controller, c.model.engine == .mpv, let core = c.mpv else { return [] }
        guard !configured.isEmpty else { return [] }
        var notices: [String] = []
        let source = await core.playbackSnapshot()
        if source.width > 0 && source.height > 0 {
            if !c.configuration.softwareRendering {
                var next = geometry
                if (try? Self.validateGeometry(next, width: source.width, height: source.height)) == nil {
                    next.crop = nil
                    notices.append(FL("新视频尺寸不容纳之前的裁剪，已重置裁剪区域"))
                }
                if configured.contains(.geometry) { try await applyGeometry(next) }
                var nextColor = color
                if let profile = nextColor.iccProfile, !FileManager.default.isReadableFile(atPath: profile.path) {
                    nextColor.iccProfile = nil; notices.append(FL("ICC文件无法访问，本次已关闭ICC配置"))
                }
                if configured.contains(.color) { try await applyColor(nextColor) }
                if configured.contains(.interpolation), !c.currentAudioSettings.passthrough { try await applyInterpolation(interpolation) }
                if configured.contains(.quality), let qualityPreset { try await applyQualityPreset(qualityPreset) }
            }
            if configured.contains(.deinterlace) { try await applyDeinterlace(deinterlace) }
        }
        if configured.contains(.audio), !c.currentAudioSettings.passthrough { try await applyAudio(audio) }
        nativeState = try await readNativeState()
        return notices
    }

    @discardableResult public func readNativeState() async throws -> AdvancedMediaNativeState {
        let (c, core) = try context()
        let generation = c.generation
        let snapshot = try await core.propertySnapshot([
            "video-crop", "video-scale-x", "video-scale-y", "video-pan-x", "video-pan-y", "deinterlace", "deinterlace-active",
            "video-frame-info/interlaced", "interpolation", "display-sync-active", "tscale", "display-fps", "tone-mapping",
            "target-prim", "target-trc", "target-peak", "icc-profile", "audio-channels", "audio-out-params", "af"
        ])
        guard c.generation == generation, c.mpv === core else { throw CancellationError() }
        var readGeometry = AdvancedVideoGeometry()
        let crop = snapshot.strings["video-crop"] ?? ""
        if let expression = try? NSRegularExpression(pattern: #"^(\d+)x(\d+)\+(\d+)\+(\d+)$"#),
           let match = expression.firstMatch(in: crop, range: NSRange(crop.startIndex..., in: crop)) {
            let values = (1...4).compactMap { Range(match.range(at: $0), in: crop).flatMap { Int(crop[$0]) } }
            if values.count == 4 { readGeometry.crop = .init(x: values[2], y: values[3], width: values[0], height: values[1]) }
        }
        readGeometry.scaleX = snapshot.values["video-scale-x"]?.double ?? 1
        readGeometry.scaleY = snapshot.values["video-scale-y"]?.double ?? 1
        readGeometry.panX = snapshot.values["video-pan-x"]?.double ?? 0
        readGeometry.panY = snapshot.values["video-pan-y"]?.double ?? 0
        let audioOut = snapshot.values["audio-out-params"] ?? .null
        let filters = snapshot.values["af"] ?? .null
        let state = AdvancedMediaNativeState(
            controllerGeneration: generation, nativeGeneration: snapshot.generation, geometry: readGeometry,
            deinterlace: AdvancedDeinterlaceMode(rawValue: snapshot.strings["deinterlace"] ?? ""),
            deinterlaceActive: snapshot.values["deinterlace-active"]?.bool,
            sourceInterlaced: snapshot.values["video-frame-info/interlaced"]?.bool,
            interpolationEnabled: snapshot.values["interpolation"]?.bool ?? false,
            displaySyncActive: snapshot.values["display-sync-active"]?.bool,
            temporalScaler: snapshot.strings["tscale"], displayFPS: snapshot.values["display-fps"]?.double,
            toneMapping: snapshot.strings["tone-mapping"], targetPrimaries: snapshot.strings["target-prim"],
            targetTransfer: snapshot.strings["target-trc"], targetPeak: snapshot.strings["target-peak"],
            iccProfileConfigured: !(snapshot.strings["icc-profile"] ?? "").isEmpty,
            audioLayout: snapshot.strings["audio-channels"],
            audioOutputChannels: audioOut["channel-count"].double.map(Int.init),
            audioOutputSampleRate: audioOut["samplerate"].double.map(Int.init),
            audioFilterNames: filters.items.compactMap { $0["name"].text })
        _ = try await core.propertySnapshot([], expectedGeneration: snapshot.generation)
        guard c.generation == generation, c.mpv === core else { throw CancellationError() }
        nativeState = state
        return state
    }

    public static func validateGeometry(_ settings: AdvancedVideoGeometry, width: Int, height: Int) throws {
        guard [settings.scaleX, settings.scaleY].allSatisfy({ $0.isFinite && (0.0625...16).contains($0) }),
              [settings.panX, settings.panY].allSatisfy({ $0.isFinite && (-3...3).contains($0) }) else { throw invalid(FL("缩放或平移参数无效")) }
        if let crop = settings.crop {
            guard crop.x >= 0, crop.y >= 0, crop.width > 0, crop.height > 0,
                  width > 0, height > 0, crop.width <= width, crop.height <= height,
                  crop.x <= width - crop.width, crop.y <= height - crop.height else { throw invalid(FL("裁剪区域超出源视频边界")) }
        }
    }

    public static func audioFilters(_ settings: AdvancedAudioProcessingSettings, base: FlayerAudioSettings) throws -> String {
        guard settings.sampleRate.map({ (8000...192000).contains($0) }) ?? true,
              settings.balance.isFinite, (-1...1).contains(settings.balance),
              settings.stereoWidth.isFinite, (0...2).contains(settings.stereoWidth),
              [settings.bassDB, settings.trebleDB].allSatisfy({ $0.isFinite && (-12...12).contains($0) }),
              settings.replayGainPreampDB.isFinite, (-15...15).contains(settings.replayGainPreampDB) else { throw invalid(FL("音频处理参数超出支持范围")) }
        let stereoEffects = settings.balance != 0 || settings.stereoWidth != 1 || settings.cancelCenter
        guard !stereoEffects || settings.channels.isExplicitStereo else { throw invalid(FL("平衡、立体声宽度或中心消除需要明确选择立体声输出")) }
        let baseFilters = try PlaybackFilterBuilder.audioFilters(base)
        var filters: [String] = []
        switch settings.channels {
        case .automatic: break
        case .mono: filters.append("aformat=channel_layouts=mono")
        case .stereo, .leftToBoth, .rightToBoth, .swapStereo: filters.append("aformat=channel_layouts=stereo")
        case .surround51: filters.append("aformat=channel_layouts=5.1")
        case .surround71: filters.append("aformat=channel_layouts=7.1")
        }
        if settings.channels == .leftToBoth { filters.append("pan=stereo|c0=c0|c1=c0") }
        if settings.channels == .rightToBoth { filters.append("pan=stereo|c0=c1|c1=c1") }
        if settings.channels == .swapStereo { filters.append("pan=stereo|c0=c1|c1=c0") }
        if settings.cancelCenter { filters.append("pan=stereo|c0=0.5*c0-0.5*c1|c1=0.5*c1-0.5*c0") }
        if settings.balance != 0 { filters.append("stereotools=balance_out=\(decimal(settings.balance))") }
        if settings.stereoWidth != 1 { filters.append("extrastereo=m=\(decimal(settings.stereoWidth)):c=0") }
        if settings.bassDB != 0 { filters.append("bass=g=\(decimal(settings.bassDB)):f=110") }
        if settings.trebleDB != 0 { filters.append("treble=g=\(decimal(settings.trebleDB)):f=4000") }
        if let compressor = settings.compressor {
            guard compressor.thresholdDB.isFinite, (-60 ... -1).contains(compressor.thresholdDB),
                  compressor.ratio.isFinite, (1...20).contains(compressor.ratio),
                  compressor.makeupDB.isFinite, (0...24).contains(compressor.makeupDB) else { throw invalid(FL("压缩器参数无效")) }
            filters.append("acompressor=threshold=\(decimal(pow(10, compressor.thresholdDB / 20))):ratio=\(decimal(compressor.ratio)):makeup=\(decimal(pow(10, compressor.makeupDB / 20))):attack=10:release=100")
        }
        if let echo = settings.echo {
            guard echo.delayMilliseconds.isFinite, (10...1000).contains(echo.delayMilliseconds),
                  echo.decay.isFinite, (0.01...0.9).contains(echo.decay) else { throw invalid(FL("回声参数无效")) }
            filters.append("aecho=0.8:0.9:\(decimal(echo.delayMilliseconds)):\(decimal(echo.decay))")
        }
        if settings.softClip { filters.append("asoftclip=type=tanh:threshold=0.95:output=0.95") }
        if let rate = settings.sampleRate { filters.append("aresample=\(rate)") }
        // The base EQ/normalizer is composed, not silently replaced.
        if baseFilters.hasPrefix("lavfi=["), baseFilters.hasSuffix("]") { filters.append(String(baseFilters.dropFirst(7).dropLast())) }
        return filters.isEmpty ? "" : "lavfi=[" + filters.joined(separator: ",") + "]"
    }

    private func context(gpu: Bool = false) throws -> (PlaybackCoordinator, MPVBackend) {
        guard let c = controller, c.model.engine == .mpv, let core = c.mpv else { throw unsupported(FL("此处理需要已加载的mpv内核")) }
        guard !gpu || !c.configuration.softwareRendering else { throw unsupported(FL("软件渲染回退不支持该处理，请切换OpenGL显示面")) }
        return (c, core)
    }
    private func begin(_ domain: Domain, gpu: Bool = false) throws -> Operation {
        try Task.checkCancellation()
        let (c, core) = try context(gpu: gpu)
        fences[domain]?.cancel()
        revisions[domain, default: 0] &+= 1
        let fence = MPVPropertyTransactionFence()
        fences[domain] = fence
        return .init(controller: c, core: core, mediaGeneration: c.generation,
                     domain: domain, revision: revisions[domain]!, fence: fence)
    }
    private func finish(_ operation: Operation) {
        if fences[operation.domain] === operation.fence { fences[operation.domain] = nil }
    }
    private func check(_ operation: Operation) throws {
        try Task.checkCancellation()
        guard !operation.fence.isCancelled, operation.controller.generation == operation.mediaGeneration,
              operation.controller.mpv === operation.core, revisions[operation.domain] == operation.revision else { throw CancellationError() }
    }
    private func transact(_ operation: Operation, nativeGeneration: UInt64, changes: [MPVPropertyMutation],
                          fallback: [String: MPVPropertyMutation] = [:]) async throws {
        try check(operation)
        // A touched but uncommitted domain must replay its old committed value
        // after a source change; mpv options otherwise persist across loadfile.
        configured.insert(operation.domain)
        _ = try await operation.core.applyPropertyTransaction(changes, expectedGeneration: nativeGeneration,
            namespace: transactionNamespace, domain: operation.domain.rawValue, revision: operation.revision,
            fence: operation.fence, rollbackFallbacks: fallback)
        try check(operation)
    }
    private static func cropString(_ crop: AdvancedCropRect?) -> String {
        crop.map { "\($0.width)x\($0.height)+\($0.x)+\($0.y)" } ?? ""
    }
    nonisolated private static func decimal(_ value: Double) -> String { String(format: "%.9g", locale: Locale(identifier: "en_US_POSIX"), value) }
    private static func invalid(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message) }
    private func invalid(_ message: String) -> FlayerError { Self.invalid(message) }
    private func unsupported(_ message: String) -> FlayerError { .init(category: .unsupportedFormat, message: message, recoveries: [.switchEngine(.mpv)]) }
}
