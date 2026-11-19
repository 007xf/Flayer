import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The audio settings pane (audio-ui-design section 2): the loudness picker and the legacy toggle, the provider row in its three states,
/// the remembered-devices list, the layout of the new rows in the long languages, and the sidebar search. Fake devices and a fake player
/// only: no real output device, no sound.
@MainActor
@Suite("Audio settings pane", .serialized)
struct AudioSettingsPaneTests {
    private func inLanguage<T>(_ language: FlayerL10n.Language, _ body: () -> T) -> T {
        FlayerL10n.$override.withValue(language) { body() }
    }

    private func fitted<V: View>(_ view: V, width: CGFloat) -> CGSize {
        NSHostingView(rootView: view.frame(width: width, alignment: .topLeading)).fittingSize
    }

    // MARK: Picker and preferences (through the fake host)

    @Test func theLoudnessPickerListsTheFiveChoicesInOrder() {
        inLanguage(.zhHans) {
            #expect(AudioLoudnessChoice.allCases.map(\.title) == ["自动", "关闭", "轻", "强", "精确"])
            #expect(AudioEffectMode.allCases.map(\.title) == ["智能", "原声", "夜间", "人声", "自定义"])
        }
    }

    @Test func aPreferencesFileWithTheLegacyToggleBecomesLightAndThePickerThenDrivesAPlayerThatIsRunning() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        let file = folder.appendingPathComponent("preferences.json")
        let writer = FlayerPreferencesStore(fileURL: file)
        writer.value.audio.normalize = true
        // The file as an older build left it: the legacy toggle on, nothing of the audio effects migrated.
        let store = FlayerPreferencesStore(fileURL: file)
        #expect(store.value.audio.normalize && !store.value.audioEffects.loudnessMigrated && store.value.audioEffects.loudness == .automatic)

        // The controller the store drives is the one with the fake player behind it.
        let rig = AudioRig(attach: false)
        let session = FlayerSession(controller: harness.coordinator)
        let service = try #require(harness.coordinator.commandRuntime?.mediaService)
        service.audioEffects = rig.controller
        store.attach(to: session)
        defer { rig.controller.stop() }
        #expect(store.value.audioEffects.loudness == .light, "the value the picker shows after the migration")
        #expect(!store.value.audio.normalize, "the old toggle is cleared and its row is gone")
        await rig.open(AudioRig.film51)
        #expect(rig.controller.settings?.loudness == .light)
        let lightGraph = rig.host.graph(.norm)
        #expect(lightGraph != nil, "an explicit 轻 runs the normaliser on a film")

        // A pick in the pane is a write to the store; the running controller follows at once.
        store.value.audioEffects.loudness = .strong
        await rig.settled()
        #expect(rig.controller.settings?.loudness == .strong)
        #expect(rig.host.graph(.norm) != nil && rig.host.graph(.norm) != lightGraph, "the plan changed in the running chain")
        store.value.audioEffects.loudness = .off
        await rig.settled()
        #expect(rig.host.graph(.norm) == nil)

        // The default mode: 原声 takes the effects out of the chain.
        store.value.audioEffects.loudness = .strong
        await rig.settled()
        store.value.audioEffects.mode = .original
        await rig.settled()
        #expect(rig.controller.settings?.mode == .original)
        #expect(rig.host.activeLabels.isEmpty, "原声: no effect instance is active")

        // The surround and system-spatial switches reach the controller as well.
        store.value.audioEffects.mode = .smart
        store.value.audioEffects.surround = false
        store.value.audioEffects.allowSystemSpatial = true
        await rig.settled()
        #expect(rig.controller.settings?.surround == false && rig.controller.settings?.allowSystemSpatial == true)
        await harness.coordinator.shutdown()
        withExtendedLifetime(session) {}
    }

    @Test func theStoreKeepsTheChoicesInTheFileAndTheMigrationRunsOnlyOnce() throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("preferences.json")
        let store = FlayerPreferencesStore(fileURL: file)
        store.value.audioEffects.loudness = .precise
        store.value.audioEffects.mode = .night
        store.value.audioEffects.allowSystemSpatial = true
        let again = FlayerPreferencesStore(fileURL: file)
        #expect(again.value.audioEffects.loudness == .precise && again.value.audioEffects.mode == .night && again.value.audioEffects.allowSystemSpatial)
    }

    // MARK: The provider row

    @Test func theSurroundRowSaysWhatTheProviderCan() {
        inLanguage(.zhHans) {
            let available = AudioSurroundSettingsStatus(provider: .sofalizer(sofaPath: "/data/x.sofa"))
            #expect(available.value == "可用" && available.canSurround && available.showsDataRow)
            #expect(available.caption == "SADIE II · KU100 人头录音")
            #expect(available.note.contains("SADIE II 数据库，University of York，Apache-2.0 许可。"))

            let fallback = AudioSurroundSettingsStatus(provider: .headphoneFallback(hrirByChannels: [6: "a.wav"]))
            #expect(fallback.value == "备用方式" && fallback.canSurround && fallback.showsDataRow)
            #expect(fallback.note == "当前运行库缺少完整环绕滤镜，改用简化的环绕方式，效果稍弱。")

            let unavailable = AudioSurroundSettingsStatus(provider: .unavailable)
            // Changed on purpose (design review S7, audio-ui-design 2.3.2): with both missing the row is shown, valued 不可用.
            #expect(unavailable.value == "不可用" && !unavailable.canSurround && unavailable.showsDataRow)
            #expect(unavailable.note == "耳机环绕不可用：缺少环绕滤镜和数据文件。")

            let missing = AudioSurroundSettingsStatus(kind: .unavailable(dataMissing: true), missingDataFile: "x.sofa")
            #expect(missing.value == "不可用" && !missing.canSurround && missing.showsDataRow)
            #expect(missing.caption == "找不到 x.sofa" && missing.note.hasPrefix("耳机环绕暂时不可用"))
        }
    }

    @Test func theGermanSearchFindsTheAudioPaneUnderBothNamesOfSpatialAudio() {
        inLanguage(.de) {
            for query in ["3d-audio", "raumklang", "räumliches audio"] {
                #expect(FlayerSettingsPane.matching(query).contains(.audio), "\(query)")
            }
        }
    }

    @Test func theSurroundStagesDecisionDrivesEveryRowState() {
        inLanguage(.zhHans) {
            func status(_ availability: AudioSurroundAvailability) -> AudioSurroundSettingsStatus {
                AudioSurroundSettingsStatus(resolution: AudioSurroundResolution(provider: .unavailable, availability: availability, sofaFile: nil))
            }
            #expect(AudioSurroundSettingsStatus(resolution: AudioSurroundResolution(provider: .sofalizer(sofaPath: "/d/x.sofa"), availability: .available, sofaFile: nil)).kind == .available)
            #expect(AudioSurroundSettingsStatus(resolution: AudioSurroundResolution(provider: .unavailable, availability: .fallback, sofaFile: nil)).kind == .fallback)
            let missing = status(.dataMissing)
            #expect(missing.kind == .unavailable(dataMissing: true) && missing.missingDataFile == AudioDataLocator.sofaFileName)
            #expect(missing.caption == "找不到 \(AudioDataLocator.sofaFileName)" && !missing.canSurround && missing.showsDataRow)
            #expect(status(.bothMissing).kind == .unavailable(dataMissing: false) && status(.bothMissing).showsDataRow)   // changed on purpose, see above
            let filter = status(.filterMissing)
            #expect(!filter.canSurround && filter.value == "不可用" && filter.showsDataRow && filter.note.hasPrefix("耳机环绕不可用：当前运行库缺少环绕滤镜"))
            let refused = status(.refused)
            #expect(!refused.canSurround && !refused.showsDataRow && refused.note.hasPrefix("耳机环绕这次启动已停用"))
            // The notes must stay true in every mode and on every output: they say playback goes on without surround and
            // never promise a stereo downmix (the original mode and multichannel outputs do not get one).
            for note in [missing.note, filter.note, refused.note] {
                #expect(note.contains("播放照常，只是没有环绕效果。") && !note.contains("立体声"), "\(note)")
            }
        }
    }

    @Test func theLiveEnvironmentReadsTheControllersProvider() throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        let rig = AudioRig(attach: false)
        let session = FlayerSession(controller: harness.coordinator)
        try #require(harness.coordinator.commandRuntime?.mediaService).audioEffects = rig.controller
        let environment = AudioSettingsEnvironment.live(session: session)
        #expect(environment.surround() == AudioSurroundSettingsStatus(kind: .unavailable(dataMissing: false)))
        rig.surround.provider = .sofalizer(sofaPath: "/data/x.sofa")
        #expect(environment.surround().kind == .available)
        rig.surround.provider = .headphoneFallback(hrirByChannels: [6: "a.wav"])
        #expect(environment.surround().kind == .fallback)
        withExtendedLifetime(session) {}
    }

    // MARK: Remembered devices

    @Test func theRememberedListShowsTheStoredEntriesAndTheCaptionsOfTheDesign() {
        inLanguage(.zhHans) {
            let environment = AudioSettingsEnvironment.standIn(memory: AudioSettingsEnvironment.fixtureMemory())
            let rows = environment.remembered()
            #expect(rows.map(\.name) == ["AirPods Pro", "HDMI 外接设备", "USB 耳机"])
            #expect(rows.map(\.caption) == ["AirPods（自动识别）\u{00A0}· 设备延迟 +0.12 秒\u{00A0}· 环绕开",
                                            "外接音箱或功放（你改过）\u{00A0}· 设备延迟 -0.04 秒",
                                            "有线耳机（自动识别）\u{00A0}· 环绕关"])
            #expect(rows.map(\.symbol) == ["airpodspro", "tv", "headphones"])
        }
    }

    @Test func deletingOneAndDeletingAllThroughTheEnvironment() {
        let environment = AudioSettingsEnvironment.standIn(memory: AudioSettingsEnvironment.fixtureMemory())
        environment.forget("fixture-hdmi")
        #expect(environment.remembered().map(\.id) == ["fixture-airpods", "fixture-usb"])
        environment.forgetAll()
        #expect(environment.remembered().isEmpty, "the empty state: no rows, the pane shows only the note")
        #expect(AudioSettingsEnvironment.standIn().remembered().isEmpty)
    }

    @Test func theLiveEnvironmentForgetsThroughTheControllerAndTheDeviceDelayGoesBack() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        let rig = AudioRig()
        defer { rig.controller.stop() }
        let session = FlayerSession(controller: harness.coordinator)
        try #require(harness.coordinator.commandRuntime?.mediaService).audioEffects = rig.controller
        let environment = AudioSettingsEnvironment.live(session: session)
        await rig.open()

        rig.controller.setDeviceDelay(0.2)
        rig.controller.setDeviceSurround(false)
        await rig.settled()
        let rows = environment.remembered()
        #expect(rows.count == 1 && rows[0].id == AudioRig.speakers.uid && rows[0].deviceClass == .builtInSpeakers)
        #expect(rows[0].delayOffset == 0.2 && rows[0].surroundOverride == false && !rows[0].classOverridden)
        #expect(rig.host.terms.last?.deviceOffset == 0.2)

        environment.forget(AudioRig.speakers.uid)
        await rig.settled()
        #expect(environment.remembered().isEmpty)
        #expect(rig.host.terms.last?.deviceOffset == 0, "a forgotten device is back to no delay in the running player")

        rig.controller.setDeviceDelay(-0.1)
        rig.controller.setDeviceClass(.externalSpeakers)
        await rig.settled()
        #expect(environment.remembered().first?.classOverridden == true && environment.remembered().first?.deviceClass == .externalSpeakers)
        environment.forgetAll()
        await rig.settled()
        #expect(environment.remembered().isEmpty && rig.host.terms.last?.deviceOffset == 0)
        withExtendedLifetime(session) {}
    }

    @Test func aStoredEntryWithoutTheRecognisedClassStillShowsAndAnOldFileDecodes() throws {
        let json = Data(#"{"entries":{"u1":{"name":"Old","delayOffset":0.05},"u2":{"classOverride":"airPods","recognisedClass":"nonsense"}}}"#.utf8)
        let memory = try JSONDecoder().decode(AudioDeviceMemory.self, from: json)
        let old = try #require(memory.entry(for: "u1"))
        #expect(old.recognisedClass == nil)
        inLanguage(.zhHans) {
            #expect(AudioRememberedDevice(uid: "u1", entry: old).caption == "（自动识别）\u{00A0}· 设备延迟 +0.05 秒")
            #expect(AudioRememberedDevice(uid: "u2", entry: memory.entry(for: "u2")!).name == "AirPods", "no name: the class names the row")
        }
        var written = AudioDeviceMemory()
        written.setDelayOffset(0.1, uid: "x", name: "N", recognised: .airPods)
        let round = try JSONDecoder().decode(AudioDeviceMemory.self, from: JSONEncoder().encode(written))
        #expect(round.entry(for: "x")?.recognisedClass == .airPods)
        // The recognised class alone does not keep an entry alive.
        written.setDelayOffset(0, uid: "x", name: "N", recognised: .airPods)
        #expect(written.entries.isEmpty)
    }

    // MARK: Layout in the long languages

    private static let longRows: [(FlayerL10n.Language, String, String)] = [
        (.de, "Externer Lautsprecher im Arbeitszimmer (Bluetooth)", "Externe Lautsprecher oder Verstärker (von Ihnen geändert) · Gerätelatenz +0,12 s · Raumklang an"),
        (.ru, "Внешняя акустическая система в кабинете", "Внешняя акустика или усилитель (изменено вами) · задержка устройства +0,12 с · объёмный звук включён"),
        (.ptBR, "Caixa de som externa do escritório", "Caixa externa ou amplificador (alterado por você) · atraso do dispositivo +0,12 s · surround ativado"),
        (.ja, "書斎の外部スピーカー（Bluetooth接続の長い名前のデバイス）", "外部スピーカーまたはアンプ（変更済み） · デバイス遅延 +0.12 秒 · サラウンドオン"),
    ]

    @Test func aRememberedDeviceRowNeverWidensItsContainerAndWrapsInsteadOfCuttingInTheLongLanguages() {
        for (language, name, caption) in Self.longRows {
            inLanguage(language) {
                var device = AudioRememberedDevice(uid: "u", entry: AudioDeviceMemoryEntry(name: name, classOverride: .externalSpeakers, delayOffset: 0.12, surroundOverride: true))
                device.name = name
                let single = fitted(AudioRememberedDeviceRow(device: AudioRememberedDevice(uid: "u", entry: AudioDeviceMemoryEntry(name: "A", delayOffset: 0.1, surroundOverride: true)), forget: {}), width: 520).height
                for width in [300, 380, 460, 520] as [CGFloat] {
                    let size = fitted(AudioRememberedDeviceRow(device: device, forget: {}), width: width)
                    #expect(size.width <= width + 0.5, "\(language.rawValue) at \(width): \(size.width)")
                    #expect(size.height >= single, "\(language.rawValue) at \(width) wraps, it does not cut")
                }
                // A long caption in the language's own words (the keys are translated in the Strings phase) wraps the same way.
                let probe = AudioSurroundDataRow(status: AudioSurroundSettingsStatus(kind: .unavailable(dataMissing: true), missingDataFile: caption))
                for width in [300, 380, 520] as [CGFloat] {
                    #expect(fitted(probe, width: width).width <= width + 0.5, "surround row \(language.rawValue) at \(width)")
                }
            }
        }
    }

    @Test func aNarrowRowTakesMoreLinesThanAWideOne() {
        let device = AudioRememberedDevice(uid: "u", entry: AudioDeviceMemoryEntry(name: Self.longRows[1].1 + " " + Self.longRows[1].2, classOverride: .externalSpeakers, delayOffset: 0.12))
        let wide = fitted(AudioRememberedDeviceRow(device: device, forget: {}), width: 520).height
        let narrow = fitted(AudioRememberedDeviceRow(device: device, forget: {}), width: 300).height
        #expect(narrow > wide)
    }

    // MARK: Search

    @Test func theSidebarSearchFindsThePaneByTheWordsOfTheNewRows() {
        for query in ["耳机环绕", "空间音频", "已记住的设备", "设备延迟", "夜间", "AirPods", "音量标准化", "均衡器"] {
            #expect(FlayerSettingsPane.matching(query).contains(.audio), "\(query)")
        }
        #expect(FlayerSettingsPane.matching("耳机环绕 弹幕").isEmpty)
    }
}
