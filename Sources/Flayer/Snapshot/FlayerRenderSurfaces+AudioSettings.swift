import AppKit
import SwiftUI

// The audio settings pane in the states of audio-ui-design section 6. Every picture and every test of the pane uses the neutral stand-ins
// below: no real output device, no stored device memory and no real surround provider is read (lead decision 5).

extension AudioSettingsEnvironment {
    /// Neutral fake devices: "AirPods Pro" (recognised, with a delay and the surround switch), "USB 耳机" (recognised, surround off) and
    /// "HDMI 外接设备" (the class changed by the user, a negative delay).
    static func fixtureMemory() -> AudioDeviceMemory {
        var memory = AudioDeviceMemory()
        memory.setDelayOffset(0.12, uid: "fixture-airpods", name: "AirPods Pro", recognised: .airPods)
        memory.setSurroundOverride(true, uid: "fixture-airpods", name: "AirPods Pro", recognised: .airPods)
        memory.setSurroundOverride(false, uid: "fixture-usb", name: FlayerRenderSampleText.pick("USB 耳机", latin: "USB Headset"), recognised: .wiredHeadphones)  // l10n-ignore
        memory.setClassOverride(.externalSpeakers, uid: "fixture-hdmi", name: FlayerRenderSampleText.pick("HDMI 外接设备", latin: "HDMI External Device"), recognised: .unknown)  // l10n-ignore
        memory.setDelayOffset(-0.04, uid: "fixture-hdmi", name: FlayerRenderSampleText.pick("HDMI 外接设备", latin: "HDMI External Device"), recognised: .unknown)  // l10n-ignore
        return memory
    }

    /// A stand-in that keeps its own memory (a delete removes the row), answers the given surround state, and confirms what it is asked.
    static func standIn(surround: AudioSurroundSettingsStatus = AudioSurroundSettingsStatus(kind: .available),
                        memory: AudioDeviceMemory = AudioDeviceMemory(), confirms: Bool = true) -> AudioSettingsEnvironment {
        final class Box { var memory: AudioDeviceMemory; init(_ memory: AudioDeviceMemory) { self.memory = memory } }
        let box = Box(memory)
        return AudioSettingsEnvironment(
            surround: { surround },
            remembered: { box.memory.remembered.map { AudioRememberedDevice(uid: $0.uid, entry: $0.entry) } },
            forget: { box.memory.remove(uid: $0) },
            forgetAll: { box.memory.removeAll() },
            confirmForgetAll: { confirms })
    }
}

extension FlayerRenderSurfaces {
    private static let audioSettingsSize = CGSize(width: 860, height: 1760)

    private static func audioSettings(_ name: String, surround: AudioSurroundSettingsStatus, devices: Bool, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: audioSettingsSize) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: audioSettingsSize) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .pane(.audio)
                    state.audioFixture = .standIn(surround: surround, memory: devices ? AudioSettingsEnvironment.fixtureMemory() : AudioDeviceMemory())
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append("The whole audio pane, drawn taller than the real window (which scrolls) so that every section is visible.")
            built.notes.append("Fake surround state and fake remembered devices only (neutral names); no output device, stored memory or surround data was read.")
            built.notes.append(note)
            return built
        }
    }

    static let audioSettingsGroup: [FlayerRenderSurface] = [
        audioSettings("settings-audio-devices", surround: AudioSurroundSettingsStatus(kind: .available), devices: true,
                      note: "Three remembered fake devices: AirPods Pro (delay, surround on), a USB headphone device (surround off), an HDMI device (class changed, negative delay); surround data available."),
        audioSettings("settings-audio-devices-empty", surround: AudioSurroundSettingsStatus(kind: .available), devices: false,
                      note: "No remembered device: only the empty note."),
        audioSettings("settings-audio-surround-unavailable", surround: AudioSurroundSettingsStatus(provider: .unavailable), devices: false,
                      note: "No surround filter and no data: the switch is disabled, no data row, the single note."),
        audioSettings("settings-audio-surround-missing", surround: AudioSurroundSettingsStatus(kind: .unavailable(dataMissing: true), missingDataFile: "SADIE-II-D1-48k.sofa"), devices: false,
                      note: "The filter exists but the data file is missing: the switch is disabled, the row names the file."),
        audioSettings("settings-audio-surround-fallback", surround: AudioSurroundSettingsStatus(provider: .headphoneFallback(hrirByChannels: [6: "hrir6.wav", 8: "hrir8.wav"])), devices: false,
                      note: "The simplified headphone filter is used: the data row says the fallback."),
    ]
}
