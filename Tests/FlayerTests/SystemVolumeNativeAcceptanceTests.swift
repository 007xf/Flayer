import AppKit
import CoreAudio
import CryptoKit
import Testing
@testable import Flayer

/// Changes only software volume/mute, with per-element exact restoration.
@Suite("System volume actual catalog commands", .serialized)
@MainActor struct SystemVolumeNativeAcceptanceTests {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["FLAYER_SYSTEM_VOLUME_ACCEPTANCE"] == "1"

    @Test(.enabled(if: enabled))
    func allFiveLeavesReadBackCoreAudioAndRestoreEveryOriginalElement() async throws {
        let device = try defaultDevice()
        let original = try snapshot(device)
        let volume = original.filter { $0.selector == kAudioDevicePropertyVolumeScalar }
        let mute = original.filter { $0.selector == kAudioDevicePropertyMute }
        let affectedVolume = volume.contains { $0.element == 0 } ? volume.filter { $0.element == 0 } : volume.filter { [1,2].contains($0.element) }
        let affectedMute = mute.first { $0.element == 0 } ?? mute.first { [1,2].contains($0.element) }
        guard !affectedVolume.isEmpty, affectedVolume.allSatisfy(\.settable), let affectedMute, affectedMute.settable else {
            throw CapabilityFailure.unsupported
        }
        var restored = false
        defer {
            if !restored {
                // Reassert all independent saved values: the device may recalculate
                // another channel by one ULP while the second channel is restored.
                for _ in 0..<4 {
                    for value in original where value.settable {
                        do { try setBits(device, value: value, bits: value.bits) }
                        catch { Issue.record("CoreAudio restore failed for element \(value.element), property \(value.kind)") }
                    }
                    if (try? original.allSatisfy { try readBits(device,value:$0) == $0.bits }) == true { break }
                }
                for value in original {
                    do { #expect(try readBits(device, value: value) == value.bits, "Original per-element bits must be restored") }
                    catch { Issue.record("CoreAudio original-value readback failed during cleanup") }
                }
            }
        }
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-volume-acceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "flayer.systemvolume.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("01 library.sqlite"))
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("02 playlist.json"), defaults: defaults), library: library, commandDefaults: defaults)
        let runtime = try #require(c.commandRuntime)
        defer { runtime.shutdown(); c.close(); library.close() }
        #expect(c.model.media == nil)
        let records = runtime.catalog.records.filter { $0.action?.name == "audio.systemVolume" }
        #expect(records.count == 5)
        let parameters = Set(records.compactMap { $0.action?.parameter })
        #expect(parameters == Set(["up", "down", "mute"]))
        var evidence: [[String: Any]] = []
        for record in records {
            let parameter = try #require(record.action?.parameter)
            if parameter == "mute" {
                let first = try readBits(device, value: affectedMute)
                for pass in 1...2 {
                    try perform(record, runtime: runtime, device: device)
                    let expected: UInt32 = pass == 1 ? (first == 0 ? 1 : 0) : first
                    try await waitBits(device, value: affectedMute, expected: expected)
                    let actual = try readBits(device, value: affectedMute)
                    #expect(actual == expected)
                    evidence.append(["commandID":record.id,"parameter":parameter,"toggle":pass,
                        "element":affectedMute.element,"expected":expected,"actual":actual])
                }
            } else {
                for boundary in [false, true] {
                    let base: Float32 = boundary ? (parameter == "up" ? 0.98 : 0.02) : 0.40
                    for (index,value) in affectedVolume.enumerated() {
                        let initial = index == 0 ? base : Float32(0.60)
                        try setBits(device, value: value, bits: initial.bitPattern)
                        try await waitScalar(device, value: value, expected: initial)
                    }
                    let before = Float32(bitPattern: try readBits(device, value: affectedVolume[0]))
                    let expected = min(max(before + (parameter == "up" ? Float32(0.05) : -Float32(0.05)), 0), 1)
                    try perform(record, runtime: runtime, device: device)
                    var actual: [[String: Any]] = []
                    for value in affectedVolume {
                        try await waitScalar(device, value: value, expected: expected)
                        let scalar = Float32(bitPattern: try readBits(device, value: value))
                        #expect(abs(scalar - expected) <= 0.000001)
                        actual.append(["element":value.element,"scalar":scalar])
                    }
                    evidence.append(["commandID":record.id,"parameter":parameter,"boundary":boundary,
                        "beforeFirstChannel":before,"expected":expected,"actualChannels":actual])
                }
            }
        }
        // Restore each channel's own saved Float32 bits, never Flayer's first-channel scalar.
        var restorationPasses = 0
        for pass in 1...4 {
            restorationPasses = pass
            for value in original where value.settable { try setBits(device, value: value, bits: value.bits) }
            try await Task.sleep(for:.milliseconds(5))
            if try original.allSatisfy({ try readBits(device,value:$0) == $0.bits }) { break }
        }
        for value in original { try await waitBits(device, value: value, expected: value.bits) }
        let restoredValues = try original.map { value -> [String: Any] in
            let bits = try readBits(device, value: value)
            #expect(bits == value.bits)
            return ["kind":value.kind,"element":value.element,"originalBits":value.bits,"restoredBits":bits,"exact":bits == value.bits]
        }
        restored = restoredValues.allSatisfy { $0["exact"] as? Bool == true }
        #expect(restored)
        if let path = ProcessInfo.processInfo.environment["FLAYER_SYSTEM_VOLUME_RESULT"] {
            let binary = try #require(Bundle(for: BundleToken.self).executableURL)
            let summary: [String: Any] = ["round":ProcessInfo.processInfo.environment["FLAYER_SYSTEM_VOLUME_ROUND"] ?? "unspecified",
                "commandCount":records.count,"parameterCount":3,"nativeReadback":evidence,
                "restoreVerified":restored,"restorationPasses":restorationPasses,"restoredElements":restoredValues,"mediaOpened":false,"audioOutputEnabled":false,
                "deviceIdentityPersisted":false,"binarySHA256":try hash(binary)]
            try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted,.sortedKeys])
                .write(to: URL(fileURLWithPath:path), options: .withoutOverwriting)
        }
    }

    private struct Saved {
        let selector: AudioObjectPropertySelector, element: UInt32, bits: UInt32, settable: Bool
        var kind: String { selector == kAudioDevicePropertyVolumeScalar ? "volume" : "mute" }
        var address: AudioObjectPropertyAddress { .init(mSelector:selector,mScope:kAudioDevicePropertyScopeOutput,mElement:element) }
    }
    private final class BundleToken: NSObject {}
    private enum CapabilityFailure: Error {
        case unavailable, unsupported, osStatus(OSStatus), changedDevice
        case scalarReadbackTimedOut(element: UInt32, expected: Float32, actual: Float32)
        case exactReadbackTimedOut(kind: String, element: UInt32, expectedBits: UInt32, actualBits: UInt32)
    }
    private func defaultDevice() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&size,&device)
        guard status == noErr, device != 0 else { throw CapabilityFailure.unavailable }
        return device
    }
    private func snapshot(_ device: AudioDeviceID) throws -> [Saved] {
        var saved: [Saved] = []
        for selector in [kAudioDevicePropertyVolumeScalar,kAudioDevicePropertyMute] {
            for element: UInt32 in [0,1,2] {
                var address = AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioDevicePropertyScopeOutput,mElement:element)
                guard AudioObjectHasProperty(device,&address) else { continue }
                var settable = DarwinBoolean(false)
                let status = AudioObjectIsPropertySettable(device,&address,&settable)
                guard status == noErr else { throw CapabilityFailure.osStatus(status) }
                let value = Saved(selector:selector,element:element,bits:0,settable:settable.boolValue)
                saved.append(.init(selector:selector,element:element,bits:try readBits(device,value:value),settable:settable.boolValue))
            }
        }
        return saved
    }
    private func readBits(_ device: AudioDeviceID, value: Saved) throws -> UInt32 {
        var address = value.address, bits: UInt32 = 0, size: UInt32 = 4
        let status = AudioObjectGetPropertyData(device,&address,0,nil,&size,&bits)
        guard status == noErr, size == 4 else { throw CapabilityFailure.osStatus(status) }
        return bits
    }
    private func setBits(_ device: AudioDeviceID, value: Saved, bits: UInt32) throws {
        var address = value.address, bits = bits
        let status = AudioObjectSetPropertyData(device,&address,0,nil,4,&bits)
        guard status == noErr else { throw CapabilityFailure.osStatus(status) }
    }
    private func perform(_ record: CommandCatalog.Record, runtime: CommandCatalogRuntime, device: AudioDeviceID) throws {
        guard try defaultDevice() == device else { throw CapabilityFailure.changedDevice }
        #expect(runtime.state(of:.init(rawValue:record.id))?.isEnabled == true)
        #expect(runtime.perform(.init(rawValue:record.id)))
    }
    private func waitScalar(_ device: AudioDeviceID, value: Saved, expected: Float32) async throws {
        for _ in 0..<100 {
            if abs(Float32(bitPattern:try readBits(device,value:value)) - expected) <= 0.000001 { return }
            try await Task.sleep(for:.milliseconds(5))
        }
        throw CapabilityFailure.scalarReadbackTimedOut(element:value.element, expected:expected,
            actual:Float32(bitPattern:try readBits(device,value:value)))
    }
    private func waitBits(_ device: AudioDeviceID, value: Saved, expected: UInt32) async throws {
        for _ in 0..<100 {
            if try readBits(device,value:value) == expected { return }
            try await Task.sleep(for:.milliseconds(5))
        }
        throw CapabilityFailure.exactReadbackTimedOut(kind:value.kind,element:value.element,expectedBits:expected,
            actualBits:try readBits(device,value:value))
    }
    private func hash(_ url: URL) throws -> String { SHA256.hash(data:try Data(contentsOf:url)).map { String(format:"%02x",$0) }.joined() }
}
