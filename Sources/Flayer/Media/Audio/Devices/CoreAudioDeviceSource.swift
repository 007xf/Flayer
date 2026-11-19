import CoreAudio
import Foundation

/// Reads the facts of output devices through public CoreAudio. Read only: nothing here changes a device,
/// plays sound or asks for a permission (no Bluetooth framework is used).
public enum CoreAudioDeviceReader {
    public static func defaultOutputDeviceID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0, device != kAudioObjectUnknown else { return nil }
        return device
    }

    public static func currentDefaultOutput() -> AudioDeviceReading? {
        defaultOutputDeviceID().flatMap(facts(for:))
    }

    /// The device with this UID (`kAudioHardwarePropertyTranslateUIDToDevice`), nil when no such device is present.
    public static func reading(forUID uid: String) -> AudioDeviceReading? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var qualifier = uid as CFString
        let status = withUnsafeMutablePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != 0, device != kAudioObjectUnknown else { return nil }
        return facts(for: device)
    }

    /// nil when the device has no UID or name (it cannot be remembered or shown).
    public static func facts(for device: AudioObjectID) -> AudioDeviceReading? {
        guard let uid = string(device, kAudioDevicePropertyDeviceUID), let name = string(device, kAudioObjectPropertyName) else { return nil }
        return AudioDeviceReading(
            uid: uid, name: name,
            manufacturer: string(device, kAudioObjectPropertyManufacturer),
            modelUID: string(device, kAudioDevicePropertyModelUID),
            modelName: string(device, kAudioObjectPropertyModelName),
            transport: transport(device), dataSource: dataSourceKind(device), outputChannels: outputChannels(device))
    }

    static func transport(_ device: AudioObjectID) -> AudioDeviceTransport {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var code = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &code) == noErr else { return .other }
        return AudioDeviceTransport(coreAudioCode: code)
    }

    /// The kind of the first selected output data source. `.none` when the device has no data source control.
    static func dataSourceKind(_ device: AudioObjectID) -> AudioDataSourceKind {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return .none }
        var ids = [UInt32](repeating: 0, count: 4)
        var size = UInt32(ids.count * MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ids) == noErr, size >= 4 else { return .none }
        var source = ids[0]
        var kindCode = UInt32(0)
        var kindAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSourceKindForID, mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
        let translated: Bool = withUnsafeMutablePointer(to: &source) { input in
            withUnsafeMutablePointer(to: &kindCode) { output in
                var translation = AudioValueTranslation(mInputData: UnsafeMutableRawPointer(input), mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                                                        mOutputData: UnsafeMutableRawPointer(output), mOutputDataSize: UInt32(MemoryLayout<UInt32>.size))
                var translationSize = UInt32(MemoryLayout<AudioValueTranslation>.size)
                return AudioObjectGetPropertyData(device, &kindAddress, 0, nil, &translationSize, &translation) == noErr
            }
        }
        // Built-in outputs use the kind code itself as the item id; keep that as the fallback.
        let kind = AudioDataSourceKind(kindCode: translated && kindCode != 0 ? kindCode : source)
        return kind
    }

    static func outputChannels(_ device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let text = value.takeRetainedValue() as String
        return text.isEmpty ? nil : text
    }
}

/// Default-output-device changes from CoreAudio: the default device itself, the device list, and the data source
/// of the current default device. Listeners run on a private serial queue and are removed by `stopListening`
/// (also on deinit).
public final class CoreAudioDeviceSource: AudioDeviceSource, @unchecked Sendable {
    private let queue = DispatchQueue(label: "flayer.audio.device-source")
    private static let queueKey = DispatchSpecificKey<Void>()

    // Everything below is touched on `queue` only.
    private var handler: (@Sendable (AudioDeviceEvent) -> Void)?
    private var systemBlocks: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var deviceListener: (device: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)?

    public init() { queue.setSpecific(key: Self.queueKey, value: ()) }

    deinit { stopListening() }

    public func currentDefaultOutput() -> AudioDeviceReading? { CoreAudioDeviceReader.currentDefaultOutput() }

    public func reading(forUID uid: String) -> AudioDeviceReading? { CoreAudioDeviceReader.reading(forUID: uid) }

    public func startListening(_ handler: @escaping @Sendable (AudioDeviceEvent) -> Void) {
        onQueue {
            removeAll()
            self.handler = handler
            let system = AudioObjectID(kAudioObjectSystemObject)
            addSystem(system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                self?.attachDataSourceListener()
                self?.handler?(.defaultDeviceChanged)
            }
            addSystem(system, kAudioHardwarePropertyDevices) { [weak self] in self?.handler?(.deviceListChanged) }
            attachDataSourceListener()
        }
    }

    public func stopListening() { onQueue { removeAll() } }

    // MARK: Queue-confined

    private func onQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil { work() } else { queue.sync(execute: work) }
    }

    private func addSystem(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fire: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in fire() }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr { systemBlocks.append((address, block)) }
    }

    /// The data source lives on the default device itself, so it follows the default device around.
    private func attachDataSourceListener() {
        removeDeviceListener()
        guard let device = CoreAudioDeviceReader.defaultOutputDeviceID() else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handler?(.dataSourceChanged) }
        if AudioObjectAddPropertyListenerBlock(device, &address, queue, block) == noErr { deviceListener = (device, address, block) }
    }

    private func removeDeviceListener() {
        if var listener = deviceListener {
            AudioObjectRemovePropertyListenerBlock(listener.device, &listener.address, queue, listener.block)
        }
        deviceListener = nil
    }

    private func removeAll() {
        removeDeviceListener()
        for var entry in systemBlocks {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &entry.0, queue, entry.1)
        }
        systemBlocks = []
        handler = nil
    }
}
