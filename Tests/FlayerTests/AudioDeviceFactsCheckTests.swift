import Foundation
import Testing
@testable import Flayer

/// The one read-only look at the real machine: run with `FLAYER_AUDIO_DEVICE_DUMP=1`. It prints what the monitor's source sees
/// for the current default output device, with the device's name replaced by its class and the UIDs reduced to their length,
/// because names and UIDs can identify a person. It reads only: no sound, no device or volume change.
@Suite("Audio device facts on this machine")
struct AudioDeviceFactsCheckTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLAYER_AUDIO_DEVICE_DUMP"] == "1"))
    func printTheCurrentDefaultOutputDeviceFacts() {
        guard let facts = CoreAudioDeviceReader.currentDefaultOutput() else {
            print("AUDIO-DEVICE-FACTS: no default output device could be read")
            return
        }
        let result = AudioDeviceClassifier.classify(facts)
        print("""
        AUDIO-DEVICE-FACTS
          name: <\(result.deviceClass.rawValue)>
          class: \(result.deviceClass.rawValue) (basis \(result.basis.rawValue), airPods family \(result.airPodsFamily?.rawValue ?? "none"))
          transport: \(facts.transport.rawValue)
          data source: \(facts.dataSource.rawValue)
          output channels: \(facts.outputChannels)
          device UID: \(facts.uid.isEmpty ? "empty" : "present, \(facts.uid.count) characters")
          manufacturer: \(facts.manufacturer == nil ? "none" : "present, \(facts.manufacturer!.count) characters")
          model UID: \(facts.modelUID == nil ? "none" : "present, \(facts.modelUID!.count) characters")
          model name: \(facts.modelName == nil ? "none" : "present, \(facts.modelName!.count) characters")
        """)
        #expect(facts.outputChannels >= 0)
    }
}
