import Foundation

// The on-screen notice of a device switch (audio-ui-design section 4), the pure half: from what the controller
// knows once the device has settled, it says whether to show a notice and which words. Timing (the device
// must stay for 1.5 s before this is asked) and the clock are the controller's; the rule and the text are here.

public enum AudioDeviceSwitchNotice {
    /// How long the device must stay put before a switch is worth a notice (seconds). The controller waits
    /// this long, then asks `decide` once.
    public static let settleSeconds = 1.5

    /// What the controller does with the notice.
    public enum Decision: Equatable, Sendable {
        /// No notice.
        case none
        /// Show it now, with this SF Symbol.
        case show(text: String, symbol: String)
        /// Playback is paused: keep it until playback resumes, and drop it if another device change comes first.
        case deferUntilPlaying(text: String, symbol: String)
    }

    public struct Inputs: Equatable, Sendable {
        /// The device the burst of changes started from (nil: none known, as at launch).
        public var previous: AudioDeviceFacts?
        /// The device it ended on.
        public var current: AudioDeviceFacts
        /// The plan of the new device differs from the one before the switch (in smart mode only matters).
        public var planChanged: Bool
        public var mode: AudioEffectMode
        /// The remembered delay offset of the new device in seconds.
        public var offset: Double
        public var paused: Bool
        /// The first open after launch, or the first media of this session: never a notice.
        public var firstOpen: Bool

        public init(previous: AudioDeviceFacts?, current: AudioDeviceFacts, planChanged: Bool, mode: AudioEffectMode = .smart,
                    offset: Double = 0, paused: Bool = false, firstOpen: Bool = false) {
            self.previous = previous; self.current = current; self.planChanged = planChanged; self.mode = mode
            self.offset = offset; self.paused = paused; self.firstOpen = firstOpen
        }
    }

    /// The rules: nothing at launch or first open; nothing when the burst ended on the device it started from
    /// (a Bluetooth reconnect storm); deferred while paused; otherwise one notice.
    public static func decide(_ i: Inputs) -> Decision {
        if i.firstOpen { return .none }
        guard let previous = i.previous else { return .none }
        if previous.uid == i.current.uid { return .none }
        let text = noticeText(i)
        let symbol = symbolName(for: i.current)
        return i.paused ? .deferUntilPlaying(text: text, symbol: symbol) : .show(text: text, symbol: symbol)
    }

    /// Smart mode and the plan changed: the effects followed the device; else the device delay when there is one; else the name.
    static func noticeText(_ i: Inputs) -> String {
        let name = i.current.name.isEmpty ? i.current.deviceClass.title : i.current.name
        if i.mode == .smart, i.planChanged { return FL("已切换到 \(verbatim: name) · 音效已按\(groupName(i.current.deviceClass))调整") }
        if abs(i.offset) >= 0.005 {
            let offset = FL("\(FlayerL10n.decimal("%+.2f", i.offset)) 秒")
            return FL("已切换到 \(verbatim: name) · 设备延迟 \(offset)")
        }
        return FL("已切换到 \(verbatim: name)")
    }

    /// 耳机 / 扬声器 / 外接设备.
    static func groupName(_ cls: AudioDeviceClass) -> String {
        switch cls {
        case .wiredHeadphones, .bluetoothHeadphones, .airPods: return FL("耳机")
        case .builtInSpeakers: return FL("扬声器")
        case .externalSpeakers, .airPlay, .unknown: return FL("外接设备")
        }
    }

    /// The SF Symbol of the device class (audio-ui-design 1.5).
    public static func symbolName(for device: AudioDeviceFacts) -> String {
        switch device.deviceClass {
        case .airPods: return device.name.localizedCaseInsensitiveContains("pro") ? "airpodspro" : "airpods"
        case .wiredHeadphones, .bluetoothHeadphones: return "headphones"
        case .builtInSpeakers: return "laptopcomputer"
        case .externalSpeakers: return device.transport.isDisplayLink ? "tv" : "hifispeaker"
        case .airPlay: return "airplayaudio"
        case .unknown: return "questionmark"
        }
    }
}
