import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The review findings of the audio interface (audio-36) that a test can state: each test names the finding it pins. Fake devices and a fake
/// player only; no real output device, no sound.
@MainActor
@Suite("Audio interface review fixes", .serialized)
struct AudioUIFixTests {
    private func inLanguage<T>(_ language: FlayerL10n.Language, _ body: () -> T) -> T {
        FlayerL10n.$override.withValue(language) { body() }
    }

    // MARK: Binding review 1: "暂停时不测量" only while paused

    @Test func theLoudnessReadoutSaysPausedOnlyWhilePausedNotWhileBufferingOrLoading() async throws {
        let r = AudioRig(); await r.open()
        #expect(!r.controller.loudnessReadout.isPaused)
        r.host.change { $0.phase = .other }                  // opening, loading, buffering, ended, failed
        #expect(!r.controller.loudnessReadout.isPaused, "buffering is not a pause")
        #expect(r.controller.hudLoudness != FL("暂停时不测量"))
        r.host.change { $0.phase = .paused }
        #expect(r.controller.loudnessReadout.isPaused)
        #expect(r.controller.hudLoudness == FL("暂停时不测量"))
        r.host.change { $0.phase = .playing }
        #expect(!r.controller.loudnessReadout.isPaused)
    }

    // MARK: Binding review 2: a device edit shows at once

    @Test func aDeviceDelayEditIsPublishedAtOnceNotAfterTheEvaluation() async throws {
        let r = AudioRig(); await r.open()
        let before = r.controller.changes.count
        r.controller.setDeviceDelay(0.02)                    // no waiting: a slow evaluation must not leave the row stale
        #expect(r.controller.changes.count > before, "the views were told")
        #expect(r.controller.deviceRow?.delayOffset == 0.02)
        let afterFirst = r.controller.changes.count
        r.controller.setDeviceDelay((r.controller.deviceRow?.delayOffset ?? 0) + 0.01)
        #expect(r.controller.changes.count > afterFirst && abs((r.controller.deviceRow?.delayOffset ?? 0) - 0.03) < 1e-9, "a second click builds on the first")
        await r.settled()
    }

    @Test func aClassEditIsPublishedAtOnce() async throws {
        let r = AudioRig(); await r.open()
        let before = r.controller.changes.count
        r.controller.setDeviceClass(.wiredHeadphones)
        #expect(r.controller.changes.count > before && r.controller.deviceRow?.deviceClass == .wiredHeadphones)
        await r.settled()
    }

    // MARK: Binding review 3: the picked device is read from CoreAudio once, not on every body evaluation

    @Test func aPickedOutputDeviceIsLookedUpOnceNotOnEveryRead() async throws {
        let r = AudioRig()
        r.source.byUID[AudioRig.airPods.uid] = AudioRig.airPods
        r.host.selectedOutputUID = AudioRig.airPods.uid
        await r.open()
        let base = r.source.uidReads
        for _ in 0..<25 { _ = r.controller.inspectorState }      // the inspector, the HUD and the meter tick read the state like this
        #expect(r.source.uidReads - base <= 1, "reads after the first: \(r.source.uidReads - base)")
        #expect(r.controller.deviceRow?.uid == AudioRig.airPods.uid)
        // A change that may alter the device drops the copy; the next read looks again, once.
        r.controller.setDeviceDelay(0.05)
        let afterEdit = r.source.uidReads
        for _ in 0..<25 { _ = r.controller.inspectorState }
        #expect(r.source.uidReads - afterEdit <= 1)
        r.host.selectedOutputUID = nil
        r.controller.audioSettingsDidChange()
        await r.settled()
        #expect(r.controller.deviceRow?.uid == AudioRig.speakers.uid, "back on the default output")
    }

    // MARK: Requirements review 2: the catalog command 音量标准化

    @Test func theNormalizeCommandSwitchesTheLoudnessOfTheRunningModeOnAndOff() async throws {
        let r = AudioRig(device: AudioRig.jack); await r.open(AudioRig.stereo)
        #expect(r.host.graph(.norm) != nil, "smart mode runs a light balance on a series")
        #expect(r.controller.toggleLoudness())
        await r.settled()
        #expect(r.controller.settings?.loudness == .off && r.host.graph(.norm) == nil, "it was on, so the command switches it off")
        #expect(r.log.values.last?.loudness == .off, "and the choice is persisted through the store's hook")
        #expect(r.controller.toggleLoudness())
        await r.settled()
        #expect(r.controller.settings?.loudness == .light && r.host.graph(.norm) != nil)
    }

    @Test func theNormalizeCommandInCustomEditsTheCustomChoiceAndInOriginalLeavesTheMode() async throws {
        var custom = AudioEffectSettings(); custom.mode = .custom
        let c = AudioRig(device: AudioRig.jack, settings: custom); await c.open(AudioRig.stereo)
        #expect(c.host.graph(.norm) == nil)
        #expect(c.controller.toggleLoudness())
        await c.settled()
        #expect(c.controller.settings?.mode == .custom && c.controller.settings?.custom.loudness == .light && c.host.graph(.norm) != nil)

        var original = AudioEffectSettings(); original.mode = .original
        let o = AudioRig(device: AudioRig.jack, settings: original); await o.open(AudioRig.stereo)
        #expect(o.controller.toggleLoudness())
        await o.settled()
        #expect(o.controller.settings?.mode == .custom && o.host.graph(.norm) != nil, "原声 runs nothing: asking for loudness is a manual edit")
    }

    @Test func theNormalizeCommandDoesNothingWithoutAttachedSettings() {
        let r = AudioRig(attach: false)
        #expect(!r.controller.toggleLoudness(), "the caller falls back to the legacy flag")
    }

    @Test func theLegacyNormalizeSwitchDrivesTheLoudnessNotTheDeadFlag() async throws {
        let r = AudioRig(device: AudioRig.jack); await r.open(AudioRig.stereo)
        var flag: Bool?
        #expect(AudioEffectController.legacyNormalizeValue(effects: r.controller, legacyFlag: false), "it shows the loudness that runs")
        AudioEffectController.setLegacyNormalize(false, effects: r.controller) { flag = $0 }
        await r.settled()
        #expect(r.controller.settings?.loudness == .off && r.host.graph(.norm) == nil && flag == nil, "switched off through the loudness, the flag untouched")
        #expect(!AudioEffectController.legacyNormalizeValue(effects: r.controller, legacyFlag: true))
        AudioEffectController.setLegacyNormalize(false, effects: r.controller) { flag = $0 }
        await r.settled()
        #expect(r.controller.settings?.loudness == .off && flag == nil, "already off: nothing toggles back on")
        AudioEffectController.setLegacyNormalize(true, effects: r.controller) { flag = $0 }
        await r.settled()
        #expect(r.controller.settings?.loudness == .light && r.host.graph(.norm) != nil && flag == nil)
    }

    @Test func theLegacyNormalizeSwitchFallsBackToTheFlagWithoutAController() {
        var flag: Bool?
        AudioEffectController.setLegacyNormalize(true, effects: nil) { flag = $0 }
        #expect(flag == true && AudioEffectController.legacyNormalizeValue(effects: nil, legacyFlag: true))
        let r = AudioRig(attach: false)
        AudioEffectController.setLegacyNormalize(false, effects: r.controller) { flag = $0 }
        #expect(flag == false && !AudioEffectController.legacyNormalizeValue(effects: r.controller, legacyFlag: false), "no attached settings: the flag")
    }

    // MARK: Requirements review 3: a reloaded live stream gets its commanded state again

    @Test func aReloadReassertsANormaliserThatWasSwitchedOffByCommand() async throws {
        let r = AudioRig(device: AudioRig.jack); await r.open(AudioRig.liveStereo, live: true)
        #expect(r.host.graph(.norm) != nil)
        r.controller.setLoudnessChoice(.off)
        await r.settled()
        let disables = { r.host.commands.filter { $0.command == "enable" && $0.argument == "0" }.count }
        #expect(disables() == 1, "the live normaliser is bypassed by command, not removed")
        await r.controller.waitForIdle()
        r.host.change { $0.audioTrack = "1" }
        await r.settled()
        #expect(disables() == 1, "nothing changed, nothing is sent")
        // The stream was loaded again: mpv rebuilt the filter from its text, enabled. The plan wants it off, so the command is sent again.
        r.controller.streamDidReload()
        await r.settled()
        #expect(disables() == 2)
    }

    // MARK: Safety review F4: a direct audio-settings write tells the controller

    @Test func aWriteThroughTheCoordinatorThatChangesTheOutputReachesTheController() async throws {
        let folder = try AudioTestSupport.makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let harness = try AudioCoordinatorHarness(folder: folder); defer { harness.close() }
        let rig = AudioRig(attach: false)
        let service = try #require(harness.coordinator.commandRuntime?.mediaService)
        service.audioEffects = rig.controller
        rig.controller.apply(settings: AudioEffectSettings()); rig.controller.start()
        await rig.open()
        let before = rig.host.terms.count
        var audio = FlayerAudioSettings(); audio.outputDeviceUID = "fixture-device"
        harness.coordinator.setAudioSettings(audio)              // what the default-device command does, with no preferences store behind it
        await rig.settled()
        #expect(rig.host.terms.count > before, "the delay of the output is written again")
        let again = rig.host.terms.count
        var equalizer = audio; equalizer.equalizerEnabled = true
        harness.coordinator.setAudioSettings(equalizer)           // not an output change: not the controller's business
        await rig.settled()
        #expect(rig.host.terms.count == again)
        rig.controller.stop()
        await harness.coordinator.shutdown()
    }

    // MARK: Design review S8: device names are never translated

    @Test func aDeviceNameThatEqualsATableKeyIsShownAsItIs() {
        // "HDMI 外接设备" is a key of the tables (a reason phrase); as a device name it is user text.
        let hdmi = AudioDeviceFacts(deviceClass: .externalSpeakers, transport: .hdmi, name: "HDMI 外接设备", uid: "fixture-hdmi")
        let airPods = AudioDeviceFacts(deviceClass: .airPods, transport: .bluetooth, name: "AirPods Pro", uid: "fixture-ap")
        for language in [FlayerL10n.Language.de, .en, .ru, .ja] {
            inLanguage(language) {
                let plain = AudioDeviceSwitchNotice.noticeText(.init(previous: airPods, current: hdmi, planChanged: false))
                #expect(plain.contains("HDMI 外接设备"), "\(language): \(plain)")
                let offset = AudioDeviceSwitchNotice.noticeText(.init(previous: airPods, current: hdmi, planChanged: false, mode: .original, offset: -0.04))
                #expect(offset.contains("HDMI 外接设备"), "\(language): \(offset)")
                let smart = AudioDeviceSwitchNotice.noticeText(.init(previous: airPods, current: hdmi, planChanged: true))
                #expect(smart.contains("HDMI 外接设备"), "\(language): \(smart)")
                let reason = AudioEffectPolicy.surroundBlockText(.notHeadphones, deviceName: "HDMI 外接设备") ?? ""
                #expect(reason.contains("HDMI 外接设备"), "\(language): \(reason)")
                #expect(hdmi.hudText.contains("HDMI 外接设备"), "\(language): \(hdmi.hudText)")
            }
        }
    }

    @Test func theVerbatimInterpolationLeavesOtherArgumentsTranslated() {
        inLanguage(.de) {
            let text = FL("已切换到 \(verbatim: "HDMI 外接设备")")
            #expect(text.hasSuffix("HDMI 外接设备") && !text.contains("已切换"))
        }
    }

    // MARK: Design review S4: "识别为" takes a space only before a Latin word

    @Test func theRecognisedCaptionSpacesOnlyBeforeLatinWordsInChinese() {
        inLanguage(.zhHans) {
            #expect(AudioEffectController.recognisedCaption("内置扬声器") == "识别为内置扬声器")
            #expect(AudioEffectController.recognisedCaption("AirPods") == "识别为 AirPods")
            #expect(AudioEffectController.recognisedCaption("5.1 音箱") == "识别为 5.1 音箱")
        }
        inLanguage(.de) {
            // The translation carries its own space; none is added on top.
            #expect(AudioEffectController.recognisedCaption("AirPods") == "Erkannt als: AirPods")
            #expect(!AudioEffectController.recognisedCaption("Eingebaute Lautsprecher").contains("  "))
        }
        inLanguage(.zhHant) {
            #expect(AudioEffectController.recognisedCaption("AirPods") == "辨識為 AirPods")
            #expect(AudioEffectController.recognisedCaption("內建揚聲器") == "辨識為內建揚聲器")
        }
    }

    // MARK: Design review M1: one control form for the custom group

    @Test func aGroupOfChoiceRowsTakesTheLowestFormAnyRowNeeds() {
        let wide = 400.0
        // Every row fits segmented: segmented.
        #expect(FlayerFit.uniformChoiceStep(rows: [(60, 160, 90), (60, 160, 90)], available: wide) == .segmented)
        // One row needs the pop-up: all of them take it.
        #expect(FlayerFit.uniformChoiceStep(rows: [(60, 160, 90), (150, 260, 90)], available: wide) == .popupOnRow)
        // One row fits neither: stacked.
        #expect(FlayerFit.uniformChoiceStep(rows: [(60, 160, 90), (350, 260, 90)], available: wide) == .stacked)
        #expect(FlayerFit.uniformChoiceStep(rows: [], available: wide) == .segmented)
    }

    @Test func theCustomGroupShowsOneFormInEveryLanguage() {
        // Beside labels of the size all rows of the lists have, the segmented forms fit in Chinese and Korean; elsewhere each row's
        // pop-up is sized to its own row's widest option (Night, Voice and Normalization share one width) and stands beside its label
        // (I-S6, I1). The group stacks only where some row's own pop-up does not fit there: the longest label is the Russian one.
        let expectations: [(FlayerL10n.Language, FlayerFit.ChoiceStep)] = [
            (.zhHans, .segmented), (.zhHant, .segmented), (.ko, .segmented),
            (.ja, .popupOnRow), (.en, .popupOnRow), (.es, .popupOnRow),
            (.de, .popupOnRow), (.fr, .popupOnRow), (.ptBR, .popupOnRow), (.ru, .stacked),
        ]
        for (language, step) in expectations {
            inLanguage(language) {
                #expect(AudioEffectInspectorSection.customChoiceStep(textScale: 1) == step, "\(language)")
            }
        }
    }

    // MARK: Design review S1: status lines of at most three lines, no doubled prefix

    @Test func theStatusRowsDropThePrefixForTheStateSentences() {
        var passthrough = AudioEffectInspectorState(); passthrough.availability = .passthrough; passthrough.statusLine = "直通中，不处理"
        var system = AudioEffectInspectorState(); system.availability = .avfoundation
        var normal = AudioEffectInspectorState(); normal.availability = .normal; normal.statusLine = "轻度音量平衡"
        var noMedia = AudioEffectInspectorState()
        noMedia.availability = .noMedia
        #expect(!AudioEffectInspectorRows(passthrough).statusPrefixed && !AudioEffectInspectorRows(system).statusPrefixed)
        #expect(AudioEffectInspectorRows(normal).statusPrefixed && AudioEffectInspectorRows(noMedia).statusPrefixed)
    }

    /// The note's text column: the tab's width less the glyph and its gap, and less the padding its plate used to have, so a little stricter than the page.
    private static var statusTextWidth: CGFloat {
        InspectorFit.contentWidth(textScale: 1) - FlayerSpace.control * 2 - FlayerMetrics.inspectorStatusGlyph - FlayerSpace.sm
    }

    /// The states the pictures show (the fixtures of the snapshot command: neutral fake devices) plus the passthrough and system-engine sentences.
    private static func shownStatusTexts() -> [(text: String, prefixed: Bool)] {
        typealias F = AudioEffectFixtureSource
        func fixture(_ device: F.Device, _ content: AudioContentFacts, mode: AudioEffectMode = .smart, _ configure: (F) -> Void = { _ in }) -> (text: String, prefixed: Bool) {
            let source = F(device: device, content: content)
            source.settings.mode = mode
            configure(source)
            let state = source.inspectorState
            return (state.statusLine, AudioEffectInspectorRows(state).statusPrefixed)
        }
        let live = AudioContentFacts(channelCount: 2, layoutName: "stereo", isLive: true, isOnlineVideo: true)
        func customised(_ source: F) { source.settings.custom.taste = .cinema; source.settings.custom.voice = .light; source.settings.custom.loudness = .light }
        return [
            fixture(F.airPods, F.film51), fixture(F.speakers, .stereo), fixture(F.speakers, live) { $0.measured = AudioMeasuredLoudness(shortTerm: -11, spread: 12); $0.jumpWasLarge = true },
            fixture(F.airPods, F.film51, mode: .original), fixture(F.airPods, F.film51, mode: .night), fixture(F.speakers, .stereo, mode: .voice),
            fixture(F.airPods, F.film51, mode: .custom, customised), fixture(F.usbHeadset, .stereo),
            fixture(F.airPods, F.film51, mode: .night) { $0.engine = .avfoundation; $0.settings.allowSystemSpatial = true },
            fixture(F.hdmi, F.film51) { $0.passthrough = true }, fixture(F.airPods, .stereo, mode: .custom, customised),
            fixture(F.speakers, F.film51, mode: .custom, customised), fixture(F.airPods, F.film51, mode: .custom) { customised($0); $0.provider = .unavailable },
            fixture(F.airPods, F.film51, mode: .custom) { customised($0); $0.systemSpatial = true },
            fixture(F.speakers, live, mode: .custom) { customised($0); $0.settings.custom.loudness = .precise },
            fixture(F.airPods, F.film51) { $0.provider = .unavailable }, fixture(F.hdmi, F.film51), fixture(F.speakers, F.film51),
            (AudioEffectPolicy.waitingText, true),
        ]
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru, .ptBR, .fr, .es, .en, .ja])
    func everyStatusLineThePicturesShowFitsInThreeLines(language: FlayerL10n.Language) {
        inLanguage(language) {
            let font = FlayerFit.nsFont(.cardCaption)
            var over: [String] = []
            for entry in Self.shownStatusTexts() {
                // What the panel prints: the state sentences as they are, every other state after "当前：".
                let shown = entry.prefixed ? FL("当前：\(entry.text)") : entry.text
                let lines = FlayerFit.titleBreak(shown, font: font, width: Self.statusTextWidth).lines
                if lines > 3 { over.append("\(lines) lines: \(shown)") }
            }
            #expect(over.isEmpty, "\(language): \(over.joined(separator: " | "))")
        }
    }

    // MARK: Lead decision 3: the HUD sums the delays

    @Test func theHUDShowsTheFileDelayAndTheDeviceOffsetAsOneSum() {
        inLanguage(.zhHans) {
            #expect(AudioEffectPolicy.hudAudioDelay(user: 0, deviceOffset: 0) == nil)
            #expect(AudioEffectPolicy.hudAudioDelay(user: 0, deviceOffset: 0.001) == nil, "an offset under 5 ms is none")
            #expect(AudioEffectPolicy.hudAudioDelay(user: 0.10, deviceOffset: 0) == "音频延迟 +0.10 s")
            #expect(AudioEffectPolicy.hudAudioDelay(user: 0.10, deviceOffset: -0.04) == "音频延迟 +0.06 s")
            #expect(AudioEffectPolicy.hudAudioDelay(user: 0, deviceOffset: -0.04) == "音频延迟 -0.04 s")
        }
    }

    // MARK: The device name through the memory (B4): the inspector's surround toggle follows a stored per-device choice

    @Test func aStoredPerDeviceSurroundChoiceIsWhatThePlanFollowsAndWhatTheRowReports() async throws {
        let r = AudioRig(device: AudioRig.jack)
        r.surround.provider = AudioEffectPolicyTests.sofa
        await r.open()
        #expect(r.controller.appliedPlan?.surround == .active)
        r.controller.setDeviceSurround(false)
        await r.settled()
        #expect(r.controller.deviceRow?.surroundOverride == false)
        #expect(r.controller.appliedPlan?.surround == .off, "the plan follows the device's own choice over the global one")
    }
}
