import AppKit
import SwiftUI

// The sections of the audio settings pane that belong to the audio effects (audio-ui-design section 2): 音效, 耳机环绕,
// AirPods 空间音频 and 已记住的设备. The controls bind to `FlayerPreferencesStore` exactly like the other panes; the store pushes a
// change of `audioEffects` to the running controller (`FlayerPreferencesStore.changed(from:)`), so a running player follows at once.
// What the settings cannot read from the preferences (the surround provider's state, the per-device memory) comes through
// `AudioSettingsEnvironment`, which the snapshot command and the tests replace by fakes.

// MARK: - The surround data row

/// What the 耳机环绕 section shows of the surround provider: the state of the data and the runtime's filters, as the audio-ui-design
/// 2.3 lists it. Pure, so that the texts and the enabling rule are tested.
struct AudioSurroundSettingsStatus: Equatable {
    enum Kind: Equatable {
        /// `sofalizer` with the data file.
        case available
        /// The `headphone` filter with the bundled impulse responses (the runtime has no `sofalizer`).
        case fallback
        /// Neither works. `dataMissing`: the filter exists but the data file does not; otherwise both are missing.
        case unavailable(dataMissing: Bool)
        /// The data file is there but the runtime has no `sofalizer` and no fallback files (no wording in the design; chosen by the integration).
        case filterMissing
        /// Every file passed its checks but the runtime refused the graph: surround stays off for the rest of the launch.
        case refused
    }

    var kind: Kind
    /// The name of the missing data file; shown only when the data is the thing that is missing (audio-ui-design 2.3.2).
    var missingDataFile: String?

    init(kind: Kind, missingDataFile: String? = nil) {
        self.kind = kind; self.missingDataFile = missingDataFile
    }

    /// The surround stage's decision: the finer states (data missing with the file name, filter missing, refused) come from here.
    init(resolution: AudioSurroundResolution) {
        switch resolution.availability {
        case .available: self.init(kind: .available)
        case .fallback: self.init(kind: .fallback)
        case .dataMissing: self.init(kind: .unavailable(dataMissing: true), missingDataFile: resolution.dataFileName)
        case .filterMissing: self.init(kind: .filterMissing)
        case .bothMissing: self.init(kind: .unavailable(dataMissing: false))
        case .refused: self.init(kind: .refused)
        }
    }

    /// The state the policy's provider value stands for. `.unavailable` carries no reason, so it reads as "both missing" (no file name is
    /// known); the surround stage's locator reports the finer state by building the status itself.
    init(provider: AudioSurroundProvider) {
        switch provider {
        case .sofalizer: self.init(kind: .available)
        case .headphoneFallback, .headphoneSpeakers: self.init(kind: .fallback)
        case .unavailable: self.init(kind: .unavailable(dataMissing: false))
        }
    }

    /// Whether any surround can run: the toggle is enabled only then.
    var canSurround: Bool {
        switch kind {
        case .unavailable, .filterMissing, .refused: return false
        case .available, .fallback: return true
        }
    }

    /// The row 环绕数据 (audio-ui-design 2.3.2) is shown in every state but the launch refusal, which has no data to report on; with both the
    /// filter and the data missing it reads 不可用 in the warning colour.
    var showsDataRow: Bool { kind != .refused }

    var value: String {
        switch kind {
        case .available: return FL("可用")
        case .fallback: return FL("备用方式")
        case .unavailable, .filterMissing, .refused: return FL("不可用")
        }
    }

    /// The second line of the row's label: the source of the data, or the name of the missing file.
    var caption: String? {
        switch kind {
        case .available, .fallback: return FL("SADIE II · KU100 人头录音")
        case .unavailable(let dataMissing): return dataMissing ? missingDataFile.map { FL("找不到 \($0)") } : nil
        case .filterMissing, .refused: return nil
        }
    }

    var note: String {
        switch kind {
        case .available: return FL("只在耳机上生效，扬声器和外接设备不受影响；立体声片源不变。环绕数据来自 SADIE II 数据库，University of York，Apache-2.0 许可。")
        case .fallback: return FL("当前运行库缺少完整环绕滤镜，改用简化的环绕方式，效果稍弱。")
        case .unavailable(let dataMissing):
            return dataMissing ? FL("耳机环绕暂时不可用，播放照常，只是没有环绕效果。重新安装 Flayer 可以恢复这个文件。")
                               : FL("耳机环绕不可用：缺少环绕滤镜和数据文件。")
        case .filterMissing: return FL("耳机环绕不可用：当前运行库缺少环绕滤镜，播放照常，只是没有环绕效果。")
        case .refused: return FL("耳机环绕这次启动已停用：运行库没有接受环绕设置，播放照常，只是没有环绕效果。")
        }
    }

    var valueStyle: AnyShapeStyle {
        switch kind {
        case .available: return AnyShapeStyle(FlayerPalette.success)
        case .fallback: return AnyShapeStyle(FlayerPalette.textSecondary)
        case .unavailable, .filterMissing, .refused: return AnyShapeStyle(FlayerPalette.warning)
        }
    }
}

// MARK: - Remembered devices

/// One remembered output device as the settings list shows it. Built from the stored entry; nothing here reads a real device.
struct AudioRememberedDevice: Identifiable, Equatable {
    let id: String
    var name: String
    /// The class the list shows: the user's correction, else what the recognition gave when the entry was written. nil: neither is known.
    var deviceClass: AudioDeviceClass?
    var classOverridden: Bool
    var delayOffset: Double
    var surroundOverride: Bool?

    init(uid: String, entry: AudioDeviceMemoryEntry) {
        id = uid
        deviceClass = entry.classOverride ?? entry.recognisedClass
        classOverridden = entry.classOverride != nil
        delayOffset = entry.delayOffset ?? 0
        surroundOverride = entry.surroundOverride
        let named = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        name = named.isEmpty ? (entry.classOverride ?? entry.recognisedClass ?? .unknown).title : named
    }

    /// The SF Symbol by class (audio-ui-design 1.5). A remembered device has no transport, so a display link is told by its name.
    var symbol: String {
        switch deviceClass {
        case .airPods?: return name.localizedCaseInsensitiveContains("pro") ? "airpodspro" : "airpods"
        case .wiredHeadphones?, .bluetoothHeadphones?: return "headphones"
        case .builtInSpeakers?: return "laptopcomputer"
        case .externalSpeakers?:
            let isDisplay = ["hdmi", "displayport", "display port", "tv"].contains { name.localizedCaseInsensitiveContains($0) }
            return isDisplay ? "tv" : "hifispeaker"
        case .airPlay?: return "airplayaudio"
        case .unknown?, nil: return "questionmark"
        }
    }

    /// Class (recognised or changed by the user), the device delay when it is not zero, and the surround switch when the device has its
    /// own; parts joined with " · ".
    var caption: String {
        var parts: [String] = []
        if let deviceClass { parts.append(deviceClass.title + (classOverridden ? FL("（你改过）") : FL("（自动识别）"))) }
        else { parts.append(FL("（自动识别）")) }
        if abs(delayOffset) >= 0.005 {
            let seconds = FL("\(FlayerL10n.decimal("%+.2f", delayOffset)) 秒")
            parts.append(FL("设备延迟 \(seconds)"))
        }
        if let surroundOverride { parts.append(surroundOverride ? FL("环绕开") : FL("环绕关")) }
        return parts.joined(separator: AudioEffectController.captionSeparator)
    }
}

/// What the audio pane needs from outside the preferences. Production reads the media service's controller; the snapshot command and
/// the tests pass stand-ins, so that no real output device or memory is read.
@MainActor
struct AudioSettingsEnvironment {
    var surround: @MainActor () -> AudioSurroundSettingsStatus
    var remembered: @MainActor () -> [AudioRememberedDevice]
    var forget: @MainActor (String) -> Void
    var forgetAll: @MainActor () -> Void
    /// Asks once before everything is forgotten.
    var confirmForgetAll: @MainActor () -> Bool

    static func live(session: FlayerSession) -> AudioSettingsEnvironment {
        AudioSettingsEnvironment(
            surround: { AudioSurroundSettingsStatus(resolution: controller(session)?.surroundResolution ?? .unavailable) },
            remembered: { (controller(session)?.rememberedDevices ?? []).map { AudioRememberedDevice(uid: $0.uid, entry: $0.entry) } },
            forget: { controller(session)?.forgetDevice(uid: $0) },
            forgetAll: { controller(session)?.forgetAllDevices() },
            confirmForgetAll: { confirmForgetAll() })
    }

    private static func controller(_ session: FlayerSession) -> AudioEffectController? { session.controller.commandRuntime?.mediaService?.audioEffects }

    /// The project's confirm pattern: a modal alert, the destructive button first, 取消 second.
    static func confirmForgetAll() -> Bool {
        let alert = NSAlert()
        alert.messageText = FL("删除所有已记住的设备？")
        alert.informativeText = FL("它们会回到自动识别。")
        alert.addButton(withTitle: FL("删除", context: "device")); alert.addButton(withTitle: FL("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// One row of the 已记住的设备 section.
struct AudioRememberedDeviceRow: View {
    let device: AudioRememberedDevice
    let forget: () -> Void

    /// The glyph plate: 26 pt, radius 8, the subtle fill of the family (audio-ui-design 2.5).
    static let plateSize: CGFloat = 26

    var body: some View {
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            Image(systemName: device.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(FlayerPalette.textSecondary)
                .frame(width: Self.plateSize, height: Self.plateSize)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FlayerPalette.fillSubtle))
                .accessibilityHidden(true)
            // The label column takes the room the button leaves and wraps at word boundaries: a device name is user text and is never cut.
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(verbatim: device.name).roomFormTitle()
                Text(device.caption).settingsCaption()
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton(FL("删除", context: "device"), role: .destructive, action: forget).fixedSize()
        }
        .accessibilityElement(children: .contain)
    }
}

/// The two-line label and the status of the 环绕数据 row. The label wraps; the value keeps its width.
struct AudioSurroundDataRow: View {
    let status: AudioSurroundSettingsStatus

    var body: some View {
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(FL("环绕数据")).roomFormTitle()
                if let caption = status.caption { Text(caption).settingsCaption() }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(status.value).foregroundStyle(status.valueStyle).fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Sections

/// 音效: the default mode, the loudness choice, pitch preservation and the user's own equalizer rows (moved from 基础处理).
struct AudioEffectsSettingsSection: View {
    @Bindable var store: FlayerPreferencesStore

    var body: some View {
        Section {
            FlayerArrangementGroup {
                SettingsPickerRow(title: FL("默认模式"), selection: $store.value.audioEffects.mode, items: AudioEffectMode.allCases.map { ($0, $0.title) })
                SettingsPickerRow(title: FL("音量标准化"), selection: $store.value.audioEffects.loudness, items: AudioLoudnessChoice.allCases.map { ($0, $0.title) })
            }
            Toggle(FL("变速时保持音高"), isOn: $store.value.audio.preservePitch)
            Toggle(FL("均衡器"), isOn: $store.value.audio.equalizerEnabled)
            if store.value.audio.equalizerEnabled {
                FlayerSettingsActionRow(title: FL("均衡器频段"),
                                        value: store.value.audio.equalizerGains.map { FlayerL10n.decimal("%+.0f", $0) }.joined(separator: " "),
                                        customLabel: AnyView(SettingsHelpLabel(FL("均衡器频段"), help: SettingsHelpText.equalizerBands, hidesSpokenTitle: true))) {
                    SettingsButton(FL("归零")) { store.value.audio.equalizerGains = Array(repeating: 0, count: store.value.audio.equalizerGains.count) }
                }
                .monospacedDigit()
            }
        } header: {
            Text(FL("音效"))
        } footer: {
            SettingsSectionFooter(id: "audio.effects") {
                SettingsNote(text: FL("智能：按输出设备（扬声器、耳机、蓝牙）和片源（声道、类型、实时响度）自动调整。音量标准化选“自动”时，音乐不做标准化，直播用快速平衡。手动改任何一项会切换到自定义。"))
            }
        }
    }
}

/// 耳机环绕: the switch for the smart, night and voice modes, the provider's state and the notes of audio-ui-design 2.3.
struct AudioSurroundSettingsSection: View {
    @Bindable var store: FlayerPreferencesStore
    let status: AudioSurroundSettingsStatus

    var body: some View {
        Section(FL("耳机环绕")) {
            // Disabled it also looks off (audio-ui-design 2.3.1); the stored choice is not touched and shows again when a provider exists.
            Toggle(isOn: Binding(get: { status.canSurround && store.value.audioEffects.surround },
                                 set: { store.value.audioEffects.surround = $0 })) {
                Text(FL("多声道片源在耳机上用环绕声")).flayerLayoutProbe("settings.title.audio.surround")
                Text(status.note).settingsExplanation("audio.surround")
            }
            .disabled(!status.canSurround)
            if status.showsDataRow { AudioSurroundDataRow(status: status) }
        }
    }
}

/// AirPods 空间音频: the switch of the AVFoundation line, its caption and the two remarks behind the info button.
struct AudioSystemSpatialSettingsSection: View {
    @Bindable var store: FlayerPreferencesStore

    var body: some View {
        Section(FL("AirPods 空间音频")) {
            Toggle(isOn: $store.value.audioEffects.allowSystemSpatial) {
                SettingsHelpLabel(FL("允许系统空间音频"), help: SettingsHelpText.systemSpatialControlCenter, SettingsHelpText.systemSpatialEngine)
                Text(FL("打开后，多声道声音交给 macOS，由系统决定是否做空间音频；Flayer 自己的耳机环绕随之关闭。")).settingsExplanation("audio.spatial")
            }
        }
    }
}

/// 已记住的设备: one row per remembered device with a delete button, 全部删除…, and the notes. The list is read again when the pane
/// appears, after each action here, and about once a second while it is shown (the inspector edits the same memory while the window is open).
struct AudioRememberedDevicesSection: View {
    let environment: AudioSettingsEnvironment
    @StateObject private var rows: FlayerLocal<[AudioRememberedDevice]>

    init(environment: AudioSettingsEnvironment) {
        self.environment = environment
        _rows = StateObject(wrappedValue: FlayerLocal(environment.remembered()))
    }

    var body: some View {
        Section {
            ForEach(rows.value) { device in
                AudioRememberedDeviceRow(device: device) {
                    environment.forget(device.id)
                    refresh()
                }
            }
            if !rows.value.isEmpty {
                HStack {
                    Spacer(minLength: 0)
                    SettingsButton(FL("全部删除…")) {
                        guard environment.confirmForgetAll() else { return }
                        environment.forgetAll()
                        refresh()
                    }
                }
            } else {
                SettingsNote(text: FL("还没有。在检查器里调整过某台设备的类型或延迟后，会出现在这里。"))
            }
        } header: {
            Text(FL("已记住的设备"))
        } footer: {
            if !rows.value.isEmpty {
                SettingsSectionFooter(id: "audio.devices") { SettingsNote(text: FL("只记你改过的东西：设备类型和设备延迟。删除后这台设备回到自动识别。")) }
            }
        }
        .onAppear { refresh() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                refresh()
            }
        }
    }

    private func refresh() {
        let current = environment.remembered()
        if current != rows.value { rows.value = current }
    }
}
