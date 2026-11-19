import Foundation

// The plain value types the audio-effect policy reads: what is known about the output device and about the
// content. Other code (the device monitor, the content-facts reader) fills these values; the policy only
// reads them. Everything here is Sendable and Equatable; the types that are stored are also Codable.
// No AppKit, no CoreAudio, no mpv.

/// What kind of output the sound goes to. The class decides which curve, whether headphone surround is
/// allowed and what `audio-channels` is asked for. `unknown` means "not recognised": the plan treats it as
/// a generic stereo device and says so.
public enum AudioDeviceClass: String, Codable, Sendable, CaseIterable {
    /// `externalSpeakers`: speakers and amplifiers over USB, HDMI or DisplayPort, a line out, and Bluetooth speakers
    /// that are recognised as such. `airPlay` is only ever automatic. `unknown`: aggregate and virtual devices and
    /// Bluetooth devices with no name evidence either way.
    case builtInSpeakers, wiredHeadphones, bluetoothHeadphones, airPods, externalSpeakers, airPlay, unknown

    /// What the device-type menu offers, in order (`airPlay` is only ever automatic).
    public static let userChoosable: [AudioDeviceClass] = [.builtInSpeakers, .wiredHeadphones, .bluetoothHeadphones, .airPods, .externalSpeakers, .unknown]

    public var isHeadphone: Bool { self == .wiredHeadphones || self == .bluetoothHeadphones || self == .airPods }
    /// Bluetooth by class (headphones). The caution about the lossy link is keyed on the transport (`AudioDeviceFacts.isBluetooth`), which also
    /// covers Bluetooth devices the classifier could not name.
    public var isBluetooth: Bool { self == .bluetoothHeadphones || self == .airPods }
}

/// How the device is connected (CoreAudio's transport type, reduced to what the feature distinguishes).
/// Bluetooth and Bluetooth LE are separate because CoreAudio reports them separately; `aggregate` (aggregate and
/// multi-output devices) and `virtual` (loopback and other software devices) hide the real device. The conversion
/// from CoreAudio's four-character code lives in the device code (`AudioDeviceReading.swift`).
public enum AudioDeviceTransport: String, Codable, Sendable, CaseIterable {
    case builtIn, bluetooth, bluetoothLE, usb, hdmi, displayPort, airPlay, aggregate, virtual, other

    public var isDisplayLink: Bool { self == .hdmi || self == .displayPort }
}

/// One output device as the policy sees it.
public struct AudioDeviceFacts: Equatable, Codable, Sendable {
    /// The effective class: what was recognised, or what the user set for this device.
    public var deviceClass: AudioDeviceClass
    public var transport: AudioDeviceTransport
    /// The name the system shows (user text; shown verbatim).
    public var name: String
    /// CoreAudio's device UID, the key of the per-device memory.
    public var uid: String
    /// The most channels the device accepts, when known. nil: not known; HDMI and DisplayPort then count as
    /// multichannel-capable and every other transport as stereo.
    public var outputChannels: Int?

    public init(deviceClass: AudioDeviceClass, transport: AudioDeviceTransport, name: String, uid: String, outputChannels: Int? = nil) {
        self.deviceClass = deviceClass; self.transport = transport; self.name = name; self.uid = uid
        self.outputChannels = outputChannels
    }

    /// Used when no device information has arrived yet.
    public static let unknown = AudioDeviceFacts(deviceClass: .unknown, transport: .other, name: "", uid: "")

    /// Bluetooth by transport or by class: the codec cannot be read, so every Bluetooth device gets the conservative set, whatever it was
    /// recognised as (a headset with no headphone word in its name, a Bluetooth speaker).
    public var isBluetooth: Bool { transport.isWireless || deviceClass.isBluetooth }

    /// Whether the sound can leave this device with more than two channels.
    public var acceptsMultichannel: Bool {
        switch deviceClass {
        case .builtInSpeakers, .wiredHeadphones, .bluetoothHeadphones, .airPods: return false
        case .externalSpeakers, .airPlay, .unknown:
            if let outputChannels { return outputChannels > 2 }
            return transport.isDisplayLink
        }
    }
}

/// What the content is, as far as the app knows. Unknown stays unknown: the plan must be sensible without a kind.
public enum AudioContentKind: String, Codable, Sendable, CaseIterable {
    case film, series, animation, documentary, music, unknown
}

/// Where the kind of a programme came from, for the explanation of a plan.
public enum AudioContentKindSource: String, Codable, Sendable {
    /// No genre information: the kind is `unknown`.
    case none
    /// Genres of a media server item.
    case mediaServer
    /// The movie / tv flag and `genre_ids` of the TMDB answer that was received for the poster match.
    case tmdb
    /// An audio-only file with no genre information counts as music.
    case audioOnly
}

/// The playing content as the policy sees it.
public struct AudioContentFacts: Equatable, Codable, Sendable {
    /// Channels of the decoded audio (`audio-params/channel-count`). 0: not known yet (no `audio-params` and no
    /// count from the container): the controller waits for source information instead of planning.
    public var channelCount: Int
    /// The layout name of `audio-params` in canonical spelling ("stereo", "5.1", "5.1(side)", "7.1"), when it
    /// names one of the common layouts; informational.
    public var layoutName: String?
    public var kind: AudioContentKind
    public var kindSource: AudioContentKindSource
    /// A live stream (`model.live != nil`); a yt-dlp video on demand is not live.
    public var isLive: Bool
    /// The source is not a file URL (web page, stream, network address) and the item has a picture.
    public var isOnlineVideo: Bool
    public var isAudioOnly: Bool
    /// Sample rate of the decoded audio, so that a filter that changes the rate can bring it back.
    public var sampleRate: Int

    public init(channelCount: Int, layoutName: String? = nil, kind: AudioContentKind = .unknown, kindSource: AudioContentKindSource = .none,
                isLive: Bool = false, isOnlineVideo: Bool = false, isAudioOnly: Bool = false, sampleRate: Int = 48000) {
        self.channelCount = channelCount; self.layoutName = layoutName; self.kind = kind; self.kindSource = kindSource
        self.isLive = isLive; self.isOnlineVideo = isOnlineVideo; self.isAudioOnly = isAudioOnly; self.sampleRate = sampleRate
    }

    public static let stereo = AudioContentFacts(channelCount: 2, layoutName: "stereo")

    /// Whether the channel layout is known.
    public var hasLayout: Bool { channelCount > 0 }

    /// "5.1", "7.1" for the common counts, else the plain count: the word used in the status line.
    public var layoutLabel: String {
        switch channelCount {
        case 3: return "3.0"
        case 4: return "4.0"
        case 5: return "5.0"
        case 6: return "5.1"
        case 7: return "6.1"
        case 8: return "7.1"
        default: return String(channelCount)
        }
    }

    // MARK: Reading mpv's layout

    /// The channel count and canonical layout name from mpv's `audio-params` (`channels` string and `channel-count`) or,
    /// when only a count is known (AVFoundation line, the observed `audioChannels`), from the count alone. The string
    /// wins when it names a layout; when it is empty or not understood the count decides. nil for no information (no
    /// string and no positive count). A name with a count that disagrees with it is trusted for the count only.
    public static func layout(mpvChannels: String?, count: Int?) -> (channelCount: Int, name: String?)? {
        let text = (mpvChannels ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if let named = namedLayout(text) {
            if let count, count > 0, count != named.channelCount { return layout(count: count) }
            return named
        }
        if let count, count > 0 { return layout(count: count) }
        if let counted = countInName(text) { return layout(count: counted) }
        return nil
    }

    /// Mono, stereo, 5.1 and 7.1 get their names; every other count has none.
    public static func layout(count: Int) -> (channelCount: Int, name: String?)? {
        switch count {
        case ..<1: return nil
        case 1: return (1, "mono")
        case 2: return (2, "stereo")
        case 6: return (6, "5.1")
        case 8: return (8, "7.1")
        default: return (count, nil)
        }
    }

    private static func namedLayout(_ text: String) -> (channelCount: Int, name: String?)? {
        switch text {
        case "mono", "1.0": return (1, "mono")
        case "stereo", "2.0": return (2, "stereo")
        case "5.1", "5.1(back)", "5.1(alsa)": return (6, "5.1")
        // 5.1 with the surround pair at the side: the form many encoders and mpv's default 5.1 map use.
        case "5.1(side)": return (6, "5.1(side)")
        case "7.1", "7.1(wide)", "7.1(wide-side)", "7.1(alsa)": return (8, "7.1")
        default: return nil
        }
    }

    /// `3.0`, `4.0`, `5.0(side)`, `6.1`, `7.1(rear)`, `hexagonal`: mpv names that the table does not list. A leading `a.b` gives
    /// a + b channels; `unknownN` (mpv's name for unnamed maps) gives N.
    private static func countInName(_ text: String) -> Int? {
        if text.hasPrefix("unknown"), let n = Int(text.dropFirst("unknown".count)), n > 0 { return n }
        let head = text.prefix { $0.isNumber || $0 == "." }
        let parts = head.split(separator: ".")
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), a + b > 0 else { return nil }
        return a + b
    }
}

/// A summary of the loudness meter (`@mi`, read at about 1 Hz while playing). All values are LUFS or LU.
public struct AudioMeasuredLoudness: Equatable, Sendable {
    /// Short-term loudness (EBU S, 3 s) now.
    public var shortTerm: Double?
    /// Largest minus smallest short-term value over the recent window: how much the level jumps.
    public var spread: Double?
    public init(shortTerm: Double? = nil, spread: Double? = nil) { self.shortTerm = shortTerm; self.spread = spread }
}
