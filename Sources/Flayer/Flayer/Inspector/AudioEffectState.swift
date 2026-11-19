import Foundation
import Observation

/// Counts the changes of the audio-effect state so that the views that show it refresh (the same device as
/// `FlayerVideoPreferenceChanges`). The controller bumps it whenever it publishes.
@Observable @MainActor
final class AudioEffectStateChanges {
    var count = 0
}

/// Everything the audio section of the inspector and the HUD read, as one value. The controller builds it from its published
/// state; the snapshot command builds it from fixtures. Every sentence in it (status line, HUD strings, level words) is the
/// model's: the views show it verbatim.
struct AudioEffectInspectorState: Equatable {
    var settings = AudioEffectSettings()
    var availability: AudioEffectController.Availability = .noMedia
    var statusLine = AudioEffectPolicy.waitingText
    var device: AudioEffectController.DeviceRow?
    var loudness = AudioEffectController.LoudnessReadout(isVisible: false, isPaused: false, shortTerm: nil, spread: nil, target: nil,
                                                          levelWord: nil, showsJumpChip: false)
    /// The surround state of the applied plan (nil: no plan yet).
    var surround: AudioSurroundState?
    var isLive = false
    var hudEffect: String?
    var hudEffectPieces: [String] = []
    var hudLoudness = "—"
    var hudLoudnessPieces: [String] = ["—"]
    var hudDeviceDelay: String?
    /// The remembered offset of the output device in seconds (0 when none or not on the mpv line): the HUD adds it to the file's delay.
    var hudDeviceDelaySeconds = 0.0

    static let idle = AudioEffectInspectorState()
}

/// What a view needs of the audio-effect controller: the state to show and the intents the user can express. The controller is the
/// production implementation; the snapshot command uses a stand-in so that no picture reads the real output devices.
@MainActor protocol AudioEffectInspecting: AnyObject {
    var changes: AudioEffectStateChanges { get }
    var inspectorState: AudioEffectInspectorState { get }
    func setMode(_ mode: AudioEffectMode)
    func editEffect(_ change: (inout AudioCustomEffects) -> Void)
    func setNightStrength(_ strength: AudioEffectStrength)
    func setVoiceStrength(_ strength: AudioEffectStrength)
    func setDeviceClass(_ deviceClass: AudioDeviceClass?)
    func setDeviceDelay(_ seconds: Double)
    /// The remembered surround choice of the shown device (the plan follows it over the custom toggle).
    func setDeviceSurround(_ enabled: Bool?)
    /// The device row opens expanded (the snapshot command photographs that state; the controller never asks for it).
    var startsWithDeviceAdjustment: Bool { get }
}

extension AudioEffectInspecting {
    func setDeviceSurround(_ enabled: Bool?) {}
    var startsWithDeviceAdjustment: Bool { false }
}

extension AudioEffectController: AudioEffectInspecting {
    var inspectorState: AudioEffectInspectorState {
        AudioEffectInspectorState(settings: settings ?? AudioEffectSettings(), availability: availability, statusLine: statusLine,
                                  device: deviceRow, loudness: loudnessReadout, surround: appliedPlan?.surround,
                                  isLive: appliedInputs?.content.isLive ?? false, hudEffect: hudEffect, hudEffectPieces: hudEffectPieces,
                                  hudLoudness: hudLoudness, hudLoudnessPieces: hudLoudnessPieces,
                                  hudDeviceDelay: hudDeviceDelay, hudDeviceDelaySeconds: hudDeviceDelaySeconds)
    }
}

/// Where the views find the controller. In the snapshot command the real controller is never reached (it would read the machine's
/// output devices): a surface installs a stand-in, and without one the views show the idle state.
@MainActor enum AudioEffectInspectorSources {
    static var stand: (any AudioEffectInspecting)?

    static func source(for session: FlayerSession) -> (any AudioEffectInspecting)? {
        if FlayerSnapshotMode.isActive { return stand }
        return session.controller.commandRuntime?.mediaService?.audioEffects
    }
}

/// The rows the audio section shows for a state (audio-ui-design 1.2 to 1.6), decided in one place so that a test can state them.
struct AudioEffectInspectorRows: Equatable {
    let modeEnabled: Bool
    let status: String
    /// Passthrough: the pill that opens 设置 › 音频.
    let offersAudioSettings: Bool
    let showsDevice: Bool
    /// The status line is a sentence of its own (passthrough, the system engine) and is shown without "当前：".
    let statusPrefixed: Bool
    /// 夜间 or 人声: the one 强度 row of that mode.
    let strengthMode: AudioEffectMode?
    let showsCustomRows: Bool
    let showsLoudness: Bool
    /// The headphone-surround toggle: whether it can be switched, and the one reason when it cannot.
    let surroundEnabled: Bool
    let surroundReason: String?
    let preciseDisabled: Bool
    let liveCaption: String?
    /// The equalizer is the one control of the AVFoundation line; passthrough takes it away like everything else.
    let equalizerEnabled: Bool

    init(_ state: AudioEffectInspectorState) {
        let normalOrIdle = state.availability != .passthrough && state.availability != .avfoundation
        modeEnabled = normalOrIdle
        status = state.statusLine
        statusPrefixed = normalOrIdle
        offersAudioSettings = state.availability == .passthrough
        showsDevice = state.device != nil
        strengthMode = normalOrIdle && (state.settings.mode == .night || state.settings.mode == .voice) ? state.settings.mode : nil
        showsCustomRows = normalOrIdle && state.settings.mode == .custom
        showsLoudness = normalOrIdle && state.loudness.isVisible
        let name = state.device?.name ?? ""
        let reason: String?
        if case .blocked(let block)? = state.surround {
            reason = AudioEffectPolicy.surroundBlockText(block, deviceName: name)
        } else if state.surround == nil, let device = state.device, !device.deviceClass.isHeadphone {
            reason = AudioEffectPolicy.surroundBlockText(.notHeadphones, deviceName: name)
        } else {
            reason = nil
        }
        surroundReason = reason
        surroundEnabled = reason == nil
        preciseDisabled = state.isLive
        liveCaption = state.isLive && state.settings.mode == .custom && normalOrIdle ? AudioEffectPolicy.liveLoudnessCaption : nil
        equalizerEnabled = state.availability != .passthrough
    }
}
