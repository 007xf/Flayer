import Foundation

/// The AirPods family, only where the driver's model name says it. A user-editable device name is never enough.
public enum AirPodsFamily: String, Codable, Equatable, Sendable {
    case standard, pro, max
}

public struct AudioDeviceClassification: Equatable, Sendable {
    /// What the classification rested on, so a later screen can say "recognised as" or "not recognised".
    public enum Basis: String, Equatable, Sendable {
        /// The built-in device's data source.
        case dataSource
        /// The connection type alone.
        case transport
        /// A word in the device name (user text: a hint).
        case name
        /// The driver's model name.
        case modelName
        /// Nothing decided it.
        case unrecognised
    }

    public var deviceClass: AudioDeviceClass
    public var airPodsFamily: AirPodsFamily?
    public var basis: Basis

    public init(_ deviceClass: AudioDeviceClass, family: AirPodsFamily? = nil, basis: Basis) {
        self.deviceClass = deviceClass; airPodsFamily = family; self.basis = basis
    }
}

/// Pure device classification: transport, names and data source in, a class out. No CoreAudio here.
///
/// Rules that keep it conservative:
/// - Nothing is called headphones on a guess. The built-in device is headphones only when its data source says so;
///   Bluetooth is headphones only when the name carries a headphone word.
/// - A Bluetooth speaker cannot be told from headphones by any public interface (no class-of-device without IOBluetooth,
///   which is not used). So a Bluetooth device whose name carries a speaker word is `externalSpeakers`, one with a
///   headphone word is `bluetoothHeadphones`, one with both or neither is `unknown`. The wireless transport is not lost:
///   the facts still say Bluetooth, so the caution about the lossy link stays keyed on the transport.
/// - AirPods need a wireless transport, the word "AirPods" in the model name or the name, and a manufacturer that is
///   empty or Apple. The family comes from the model name only.
/// - The Bluetooth codec is never guessed.
public enum AudioDeviceClassifier {
    public static func classify(_ facts: AudioDeviceReading) -> AudioDeviceClassification {
        classify(transport: facts.transport, name: facts.name, dataSource: facts.dataSource,
                 manufacturer: facts.manufacturer, modelName: facts.modelName)
    }

    public static func classify(transport: AudioDeviceTransport, name: String, dataSource: AudioDataSourceKind = .none,
                                manufacturer: String? = nil, modelName: String? = nil) -> AudioDeviceClassification {
        let name = fold(name), model = fold(modelName ?? ""), maker = fold(manufacturer ?? "")
        let named = name + " | " + model
        switch transport {
        case .builtIn:
            switch dataSource {
            case .headphones: return .init(.wiredHeadphones, basis: .dataSource)
            case .internalSpeaker: return .init(.builtInSpeakers, basis: .dataSource)
            case .externalSpeaker, .lineOut, .digital: return .init(.externalSpeakers, basis: .dataSource)
            case .none, .other:
                if contains(named, wiredHeadphoneWords) { return .init(.wiredHeadphones, basis: .name) }
                return .init(.builtInSpeakers, basis: .transport)
            }
        case .usb:
            if dataSource == .headphones || (contains(named, wiredHeadphoneWords) && !contains(named, speakerWords)) {
                return .init(.wiredHeadphones, basis: dataSource == .headphones ? .dataSource : .name)
            }
            return .init(.externalSpeakers, basis: .transport)
        case .hdmi, .displayPort:
            return .init(.externalSpeakers, basis: .transport)
        case .airPlay:
            return .init(.airPlay, basis: .transport)
        case .aggregate, .virtual, .other:
            return .init(.unknown, basis: .unrecognised)
        case .bluetooth, .bluetoothLE:
            if isAirPods(name: name, model: model, maker: maker) {
                return .init(.airPods, family: airPodsFamily(model: model), basis: model.contains("airpods") ? .modelName : .name)
            }
            let speaker = contains(named, speakerWords), headphones = contains(named, bluetoothHeadphoneWords)
            if speaker && !headphones { return .init(.externalSpeakers, basis: .name) }
            if headphones && !speaker { return .init(.bluetoothHeadphones, basis: .name) }
            return .init(.unknown, basis: .unrecognised)
        }
    }

    // MARK: Word lists (lower case, folded)
    // The Chinese words are device-name hints matched against user text, not interface text: l10n-ignore on their lines.

    private static let wiredHeadphoneWords = ["headphone", "headset", "earphone", "earbud", "earpods", "耳机", "耳麦"]   // l10n-ignore
    private static let bluetoothHeadphoneWords = wiredHeadphoneWords + ["buds", "wh-1000", "wf-1000", "quietcomfort", "powerbeats", "beats studio", "beats solo", "beats fit"]
    private static let speakerWords = ["speaker", "soundbar", "sound bar", "boombox", "homepod", "sonos", "soundlink", "wonderboom", "megaboom",
                                       "jbl flip", "jbl charge", "jbl xtreme", "beats pill", "音箱", "音响", "喇叭", "echo dot", "echo studio"]   // l10n-ignore

    /// A word match on text that is user-editable, so it only ever decides between classes that are equally safe to be wrong about.
    private static func contains(_ text: String, _ words: [String]) -> Bool { words.contains { text.contains($0) } }

    private static func isAirPods(name: String, model: String, maker: String) -> Bool {
        (name.contains("airpods") || model.contains("airpods")) && (maker.isEmpty || maker.contains("apple"))
    }

    private static func airPodsFamily(model: String) -> AirPodsFamily? {
        guard model.contains("airpods") else { return nil }
        if model.contains("pro") { return .pro }
        if model.contains("max") { return .max }
        return .standard
    }

    /// Lower case, no diacritics, typographic apostrophes and dashes made plain.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2011}", with: "-")
    }
}
