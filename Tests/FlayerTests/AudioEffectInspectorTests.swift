import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The audio section of the inspector, the HUD rows and the stepper (audio-ui-design 1, 3): which rows each mode and state shows,
/// the rules of manual edits, and the layout of the four choice rows in the long languages.
@Suite("Audio effect inspector", .serialized)
@MainActor struct AudioEffectInspectorTests {
    typealias Fixture = AudioEffectFixtureSource

    private func rows(_ source: Fixture) -> AudioEffectInspectorRows { AudioEffectInspectorRows(source.inspectorState) }

    private func settled<V: View>(_ view: V, width: CGFloat, height: CGFloat = 1200) -> NSHostingView<AnyView> {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.frame(width: width, alignment: .topLeading).background(Color.white).environment(\.colorScheme, .dark)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    // MARK: Rows per mode and state

    @Test func smartAndOriginalShowOnlyTheCommonRows() {
        for mode in [AudioEffectMode.smart, .original] {
            let source = Fixture(device: Fixture.airPods, content: Fixture.film51)
            source.settings.mode = mode
            let r = rows(source)
            #expect(r.modeEnabled && r.strengthMode == nil && !r.showsCustomRows && r.showsDevice)
            #expect(r.showsLoudness == (mode == .smart), "原声 runs no meter, so no loudness row (\(mode))")
        }
    }

    @Test func nightAndVoiceAddTheirOwnStrengthRowOnly() {
        for mode in [AudioEffectMode.night, .voice] {
            let source = Fixture(device: Fixture.speakers, content: .stereo)
            source.settings.mode = mode
            let r = rows(source)
            #expect(r.strengthMode == mode && !r.showsCustomRows)
        }
    }

    @Test func customShowsTheChoiceRowsAndTheirSurroundReasons() {
        let source = Fixture(device: Fixture.airPods, content: Fixture.film51)
        source.settings.mode = .custom
        var r = rows(source)
        #expect(r.showsCustomRows && r.surroundEnabled && r.surroundReason == nil)
        source.content = .stereo
        r = rows(source)
        #expect(!r.surroundEnabled && r.surroundReason == "当前是立体声，不需要环绕。")
        source.content = Fixture.film51; source.device = Fixture.speakers
        r = rows(source)
        #expect(r.surroundReason == "只在耳机上可用。现在的输出是 MacBook Pro 扬声器。")
        source.device = Fixture.airPods; source.provider = .unavailable
        #expect(rows(source).surroundReason == "缺少环绕数据文件，详见「设置 › 音频」。")
        source.provider = .sofalizer(sofaPath: "/x.sofa"); source.systemSpatial = true
        #expect(rows(source).surroundReason == "已在设置里打开「允许系统空间音频」，耳机环绕随之关闭。")
        // Seven channels: the data covers 5.1 and 7.1 only; a layout of the user's own is the other block without a design line.
        source.systemSpatial = false; source.content = AudioContentFacts(channelCount: 7, layoutName: "6.1")
        #expect(rows(source).surroundReason == "这个声道布局用不了环绕。")
    }

    @Test func theLiveStreamTakesAwayPreciseAndSaysSo() {
        let source = Fixture(device: Fixture.speakers, content: AudioContentFacts(channelCount: 2, layoutName: "stereo", isLive: true, isOnlineVideo: true))
        source.settings.mode = .custom
        let r = rows(source)
        #expect(r.preciseDisabled && r.liveCaption == "直播用不了「精确」。你的选择留着，看普通视频时恢复。")
        source.content = .stereo
        #expect(!rows(source).preciseDisabled && rows(source).liveCaption == nil)
    }

    @Test func passthroughAndTheSystemEngineHideTheModeRowsAndKeepTheDevice() {
        let pass = Fixture(device: Fixture.hdmi, content: Fixture.film51)
        pass.passthrough = true; pass.settings.mode = .custom
        var r = rows(pass)
        #expect(!r.modeEnabled && r.offersAudioSettings && r.showsDevice && !r.showsCustomRows && !r.showsLoudness && r.strengthMode == nil)
        #expect(r.status == "音频直通已打开，声音原样交给外部解码器，音效不可用。" && !r.equalizerEnabled)
        let system = Fixture(device: Fixture.airPods, content: Fixture.film51)
        system.engine = .avfoundation; system.settings.mode = .night
        r = rows(system)
        #expect(!r.modeEnabled && !r.offersAudioSettings && r.showsDevice && r.strengthMode == nil && !r.showsLoudness && r.equalizerEnabled)
        #expect(system.inspectorState.settings.mode == .night, "the stored mode is still shown")
        #expect(r.status == "系统 AVFoundation 内核只能用均衡器。HDR 片源默认用这个内核播放。")
    }

    @Test func withoutMediaTheModeCanBePickedAndThereIsNoLoudnessRow() {
        let source = Fixture(device: Fixture.airPods, content: .stereo)
        source.hasMedia = false; source.settings.mode = .night
        let r = rows(source)
        #expect(r.modeEnabled && r.status == "等待片源信息" && r.showsDevice && !r.showsLoudness && r.strengthMode == .night)
        #expect(AudioEffectInspectorRows(.idle).showsDevice == false, "no source at all: the idle state")
    }

    // MARK: The mode-switch rule of manual edits

    @Test func aStrengthEditInsideNightOrVoiceDoesNotSwitchAndAnEffectEditInSmartDoes() {
        let source = Fixture(device: Fixture.airPods, content: Fixture.film51)
        source.setMode(.night); source.setNightStrength(.strong)
        #expect(source.settings.mode == .night && source.settings.nightStrength == .strong)
        source.setMode(.voice); source.setVoiceStrength(.light)
        #expect(source.settings.mode == .voice && source.settings.voiceStrength == .light)
        source.setMode(.smart)
        let seed = source.plan.customSeed
        source.editEffect { $0.taste = .warm }
        #expect(source.settings.mode == .custom)
        var expected = seed; expected.taste = .warm
        #expect(source.settings.custom == expected, "seeded with what the smart plan was doing, then the edit")
    }

    @Test func deviceEditsNeverSwitchTheMode() {
        let source = Fixture(device: Fixture.airPods, content: Fixture.film51)
        source.setDeviceClass(.wiredHeadphones); source.setDeviceDelay(0.05)
        #expect(source.settings.mode == .smart)
        #expect(source.inspectorState.device?.classOverridden == true && source.inspectorState.device?.delayOffset == 0.05)
    }

    @Test func theControllerPublishesWhatTheViewsNeedAndTheSameRulesHold() async {
        let rig = AudioRig(device: AudioRig.airPods)
        await rig.open(AudioRig.film51)
        let before = rig.controller.changes.count
        var state = rig.controller.inspectorState
        #expect(state.availability == .normal && state.device?.name == "AirPods Pro" && state.settings.mode == .smart)
        #expect(state.statusLine == rig.controller.statusLine && state.hudEffect == rig.controller.hudEffect)
        rig.controller.setMode(.night); rig.controller.setNightStrength(.light); await rig.settled()
        state = rig.controller.inspectorState
        #expect(state.settings.mode == .night && state.settings.nightStrength == .light)
        #expect(rig.controller.changes.count > before, "views that read `changes` refresh")
        rig.controller.setMode(.smart); rig.controller.setDeviceClass(.bluetoothHeadphones); await rig.settled()
        #expect(rig.controller.inspectorState.settings.mode == .smart)
        rig.controller.editEffect { $0.voice = .strong }; await rig.settled()
        #expect(rig.controller.inspectorState.settings.mode == .custom && rig.controller.inspectorState.settings.custom.voice == .strong)
        #expect(rig.controller.inspectorState.surround != nil)
    }

    // MARK: The stepper and the segments

    @Test func theDelayStepperKeepsItsTenthAndTheDeviceStepIsAHundredth() {
        let file = DelayStepper(title: "x", value: 0.2) { _ in }
        #expect(file.step == 0.1 && file.moved(1) == 0.2 + 0.1, "unchanged for the existing callers")
        let device = DelayStepper(title: "x", value: 0.12, step: 0.01, format: "%+.2f s") { _ in }
        #expect(abs(device.moved(1) - 0.13) < 1e-9 && abs(device.moved(-1) - 0.11) < 1e-9)
        #expect(FlayerL10n.decimal(device.format, 0.12) == "+0.12 s")
        #expect(FlayerL10n.decimal(DelayStepper(title: "x", value: 0) { _ in }.format, 0.3) == "+0.3 秒")
    }

    @Test func aSegmentIsEnabledUnlessItIsToldNotToBe() {
        #expect(FlayerSegmentItem(value: 1, title: "a").isEnabled)
        #expect(!FlayerSegmentItem(value: 1, title: "a", isEnabled: false).isEnabled)
    }

    // MARK: Loudness readout width

    @Test func theLoudnessReadoutDropsTheNumberBeforeItStacks() {
        let label = "当前响度"
        let full = AudioLoudnessReadoutLayout.decide(label: label, chip: nil, word: "适中", number: "-18 LUFS", available: 320, scale: 1)
        #expect(full == .full)
        let tight = AudioLoudnessReadoutLayout.decide(label: label, chip: nil, word: "适中", number: "-18 LUFS", available: 175, scale: 1)
        #expect(tight == .withoutNumber)
        let none = AudioLoudnessReadoutLayout.decide(label: label, chip: nil, word: "适中", number: "-18 LUFS", available: 100, scale: 1)
        #expect(none == .stacked)
        // The long German label with the chip does not fit inline at the inspector width: the number goes first.
        let german = AudioLoudnessReadoutLayout.decide(label: "Aktuelle Lautstärke", chip: "Schwankt stark", word: "Angemessen", number: "-18 LUFS",
                                                       available: InspectorFit.contentWidth(textScale: 1), scale: 1)
        #expect(german != .full)
    }

    // MARK: Layout of the choice group

    /// The four choice rows of the custom mode with the words of a language, in the section's structure.
    private func group(_ labels: (taste: String, night: String, voice: String, loudness: String), items: (off: String, light: String, mid: String, strong: String, precise: String)) -> some View {
        FlayerArrangementGroup {
            VStack(alignment: .leading, spacing: 0) {
                InspectorMenuRow(label: labels.taste, title: items.off) { Button(items.off) {} }
                FlayerChoiceRow(title: labels.night, selection: .constant(0),
                                items: [items.off, items.light, items.mid, items.strong].enumerated().map { FlayerSegmentItem(value: $0.offset, title: $0.element) })
                    .padding(.vertical, FlayerSpace.xs)
                FlayerChoiceRow(title: labels.voice, selection: .constant(0),
                                items: [items.off, items.light, items.mid, items.strong].enumerated().map { FlayerSegmentItem(value: $0.offset, title: $0.element) })
                    .padding(.vertical, FlayerSpace.xs)
                FlayerChoiceRow(title: labels.loudness, selection: .constant(0),
                                items: [items.off, items.light, items.strong, items.precise].enumerated().map { FlayerSegmentItem(value: $0.offset, title: $0.element) })
                    .padding(.vertical, FlayerSpace.xs)
            }
        }
    }

    @Test func theFourChoiceRowsStayInlineInChineseAndStackTogetherInTheLongLanguages() {
        let width = InspectorFit.contentWidth(textScale: 1)
        let zh = settled(group(("音色", "夜间", "人声", "音量标准化"), items: ("关", "轻", "中", "强", "精确")), width: width)
        FlayerL10n.$override.withValue(.zhHans) { #expect(zh.fittingSize.height < 4 * 60, "zh inline: \(zh.fittingSize)") }
        let samples: [(String, (String, String, String, String), (String, String, String, String, String))] = [
            ("de", ("Klangfarbe", "Nachtmodus", "Sprache", "Lautstärkeabgleich"), ("Aus", "Leicht", "Mittel", "Stark", "Präzise")),
            ("ru", ("Тембр", "Ночной режим", "Голос", "Выравнивание громкости"), ("Выкл.", "Слабо", "Средне", "Сильно", "Точное")),
            ("pt-BR", ("Timbre", "Modo noturno", "Voz", "Normalização do volume"), ("Desl.", "Leve", "Médio", "Forte", "Preciso")),
            ("ja", ("音色", "ナイトモード", "音声強調", "音量の標準化"), ("オフ", "弱", "中", "強", "高精度")),
        ]
        for (code, labels, items) in samples {
            let host = settled(group(labels, items: items), width: width)
            #expect(host.fittingSize.width <= width + 0.5, "\(code): never wider than the container (\(host.fittingSize.width))")
            // Either every row is inline (each about one track high) or all of them are stacked (each a label above its control).
            let single = settled(InspectorMenuRow(label: labels.0, title: items.0) { Button(items.0) {} }, width: width).fittingSize.height
            let stackedAll = host.fittingSize.height > 4 * (single + FlayerFit.segmentedTrackHeight) * 0.9
            let inlineAll = host.fittingSize.height < single * 4 + 40
            #expect(stackedAll || inlineAll, "\(code): the group does not mix forms (\(host.fittingSize.height))")
        }
    }

    @Test func theRealSectionStaysInsideTheInspectorWidthInEveryLanguage() {
        let width = InspectorFit.contentWidth(textScale: 1)
        for language in [FlayerL10n.Language.zhHans, .de, .ru, .ptBR, .ja] {
            FlayerL10n.$override.withValue(language) {
                let source = Fixture(device: Fixture.airPods, content: Fixture.film51)
                source.settings.mode = .custom; source.startsWithDeviceAdjustment = true
                let host = settled(AudioEffectInspectorSection(source: source, openAudioSettings: {}), width: width, height: 1600)
                #expect(host.fittingSize.width <= width + 0.5, "\(language): \(host.fittingSize.width)")
            }
        }
    }
}
