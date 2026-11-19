import Foundation

extension AudioDeviceTransport {
    /// Both Bluetooth flavours: CoreAudio reports Bluetooth and Bluetooth LE separately, the effects treat them alike.
    public var isWireless: Bool { self == .bluetooth || self == .bluetoothLE }

    /// From the four-character code that CoreAudio returns for `kAudioDevicePropertyTransportType`.
    public init(coreAudioCode code: UInt32) {
        switch code {
        case Self.code("bltn"): self = .builtIn
        case Self.code("usb "): self = .usb
        case Self.code("blue"): self = .bluetooth
        case Self.code("blea"): self = .bluetoothLE
        case Self.code("hdmi"): self = .hdmi
        case Self.code("dprt"): self = .displayPort
        case Self.code("airp"): self = .airPlay
        case Self.code("grup"), Self.code("agrp"): self = .aggregate
        case Self.code("virt"): self = .virtual
        default: self = .other
        }
    }

    static func code(_ text: String) -> UInt32 {
        text.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
}

/// What the built-in device's selected data source says about the physical output.
/// Only the built-in device tells speakers from the headphone jack this way.
public enum AudioDataSourceKind: String, Codable, Equatable, Sendable {
    case internalSpeaker, externalSpeaker, headphones, lineOut, digital
    /// The device has a data source of a kind this code does not know.
    case other
    /// The device has no data source control, or it could not be read.
    case none

    /// CoreAudio's kind codes (IOKit `IOAudioTypes.h`): `ispk`, `espk`, `hdpn`, `line`, `spdf`.
    public init(kindCode code: UInt32) {
        switch code {
        case AudioDeviceTransport.code("ispk"): self = .internalSpeaker
        case AudioDeviceTransport.code("espk"): self = .externalSpeaker
        case AudioDeviceTransport.code("hdpn"): self = .headphones
        case AudioDeviceTransport.code("line"): self = .lineOut
        case AudioDeviceTransport.code("spdf"): self = .digital
        default: self = .other
        }
    }
}

/// Everything public CoreAudio tells about the current default output device: the raw reading the classifier
/// works from. The Bluetooth codec is not in this list because no public interface provides it. What the policy
/// reads is `AudioDeviceFacts` (the effective class, no raw fields); `AudioDeviceFacts.init(reading:deviceClass:)`
/// builds it once the class is decided (recognised, or set by the user for this device).
public struct AudioDeviceReading: Equatable, Sendable {
    /// `kAudioDevicePropertyDeviceUID`: persistent, instance specific. The key of the per-device memory.
    public var uid: String
    /// `kAudioObjectPropertyName`. User text for Bluetooth devices: a hint, never an identity.
    public var name: String
    public var manufacturer: String?
    /// `kAudioDevicePropertyModelUID`: the same for every unit of a model, when the driver fills it.
    public var modelUID: String?
    /// `kAudioObjectPropertyModelName`.
    public var modelName: String?
    public var transport: AudioDeviceTransport
    public var dataSource: AudioDataSourceKind
    /// Number of output channels of the device's stream configuration; 0 when unknown.
    public var outputChannels: Int

    public init(uid: String, name: String, manufacturer: String? = nil, modelUID: String? = nil, modelName: String? = nil,
                transport: AudioDeviceTransport, dataSource: AudioDataSourceKind = .none, outputChannels: Int = 2) {
        self.uid = uid; self.name = name; self.manufacturer = manufacturer; self.modelUID = modelUID; self.modelName = modelName
        self.transport = transport; self.dataSource = dataSource; self.outputChannels = outputChannels
    }
}

extension AudioDeviceFacts {
    /// The policy's view of a reading: the effective class (`AudioDeviceClassifier` result or the user's per-device
    /// choice) replaces the raw fields the classifier used; a channel count of 0 means "not known".
    public init(reading: AudioDeviceReading, deviceClass: AudioDeviceClass) {
        self.init(deviceClass: deviceClass, transport: reading.transport, name: reading.name, uid: reading.uid,
                  outputChannels: reading.outputChannels > 0 ? reading.outputChannels : nil)
    }
}
