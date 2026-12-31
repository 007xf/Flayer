import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 通用

struct GeneralSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var isDefault = FlayerLocal(FlayerDefaultPlayer.isDefault())
    @StateObject private var message = FlayerLocal<String?>(nil)
    @StateObject private var language = FlayerLocal(FlayerLanguageChoice.selection)

    var body: some View {
        Form {
            Section(FL("语言")) {
                SettingsPickerRow(label: FL("界面语言"), selection: Binding(get: { language.value }, set: { chooseLanguage($0) }),
                                  items: FlayerLanguageChoice.allCases.map { ($0, $0.endonym) }) {
                    SettingsHelpLabel(FL("界面语言"), help: SettingsHelpText.interfaceLanguage)
                }
                .disabled(!FlayerLanguageChoice.isAvailable)
                .onAppear { language.value = FlayerLanguageChoice.selection }
            }
            Section(FL("Flayer 更新")) {
                FlayerUpdateSettingsRows()
            }
            Section(FL("启动与退出")) {
                Toggle(FL("记忆播放位置，下次从中断处继续"), isOn: $store.value.resumePlayback)
                Toggle(FL("启动时自动打开上次播放的文件"), isOn: $store.value.reopenLastOnLaunch)
                Toggle(FL("播放中退出前确认"), isOn: $store.value.confirmQuitWhilePlaying)
            }
            Section(FL("菜单栏")) {
                Toggle(FL("在菜单栏中显示 Flayer"), isOn: $store.value.showMenuBarItem)
            }
            Section(FL("默认播放器")) {
                FlayerSettingsActionRow(title: FL("常见视频与音频格式")) {
                    if isDefault.value {
                        Label(FL("Flayer 已是默认播放器"), systemImage: "checkmark.circle.fill").foregroundStyle(FlayerPalette.success)
                    } else {
                        SettingsButton(FL("设为默认播放器…")) { setDefault() }
                    }
                }
                if let text = message.value { SettingsNote(text: text) }
            }
            Section(FL("隐私")) {
                Toggle(FL("记录播放历史与媒体库"), isOn: $store.value.persistHistory)
                SettingsNote(text: FL("关闭后不再写入新的历史记录和播放位置；已有记录可在“播放列表与媒体库”中清除。"))
                OnlinePosterMatchingSection(session: session)
            }
            Section(FL("外部链接")) {
                ExternalLinkSourcesRows()
            }
        }
    }

    private func chooseLanguage(_ choice: FlayerLanguageChoice) {
        language.value = choice
        // Picking the language already in use stores it and needs no relaunch, also while another language was pending.
        guard FlayerLanguageChoice.select(choice) else { language.value = FlayerLanguageChoice.selection; return }
        let reopen = session.reopenedAfterRelaunch
        let alert = NSAlert()
        alert.messageText = FL("重新打开 Flayer 以切换界面语言？")
        if let note = FlayerLanguageChoice.relaunchNote(hasMedia: session.hasMedia, reopening: reopen) { alert.informativeText = note }
        alert.addButton(withTitle: FL("立即重新打开"))
        alert.addButton(withTitle: FL("稍后"))
        // The choice is stored either way; the picker shows it, the language the next launch will use.
        guard alert.runModal() == .alertFirstButtonReturn else { language.value = FlayerLanguageChoice.selection; return }
        guard !FlayerLanguageChoice.relaunch(reopenLast: reopen != nil) else { return }
        let failure = NSAlert()
        failure.messageText = FL("无法自动重新打开 Flayer")
        failure.informativeText = FL("请退出 Flayer 后手动重新打开，新的界面语言会在那时生效。")
        failure.runModal()
        language.value = FlayerLanguageChoice.selection
    }

    private func setDefault() {
        let alert = NSAlert()
        alert.messageText = FL("将 Flayer 设为默认播放器？")
        alert.informativeText = FL("MP4、MKV、MOV、AVI、WebM、MP3、FLAC 等常见格式将默认用 Flayer 打开。可以随时在访达的“显示简介”中改回。")
        alert.addButton(withTitle: FL("设为默认"))
        alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            let failures = await FlayerDefaultPlayer.register()
            isDefault.value = FlayerDefaultPlayer.isDefault()
            message.value = failures.isEmpty ? FL("已设为默认播放器。") : FL("以下类型未能设置：\(failures.joined(separator: FL("、")))")
        }
    }
}

// MARK: - 播放

struct PlaybackSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared

    var body: some View {
        Form {
            Section(FL("打开媒体")) {
                Toggle(FL("打开后自动开始播放"), isOn: $store.value.autoplay)
            }
            Section(FL("跳转")) {
                SettingsStepperRow(title: FL("短跳转步长"), value: $store.value.seekStepShort, range: 1...60,
                                   step: 1, displayValue: FL("\(Int(store.value.seekStepShort)) 秒"))
                SettingsStepperRow(title: FL("长跳转步长"), value: $store.value.seekStepLong, range: 5...600,
                                   step: 5, displayValue: FL("\(Int(store.value.seekStepLong)) 秒"))
            }
            Section(FL("音量")) {
                SettingsSlider(title: FL("音量与滚轮步长"), value: $store.value.volumeStep, range: 0.01...0.2, step: 0.01) { FlayerL10n.percent($0) }
                Toggle(FL("记住上次的音量"), isOn: $store.value.rememberVolume)
            }
            if let system = session.controller.commandRuntime?.systemService {
                Section(FL("播放结束")) {
                    FlayerArrangementGroup {
                        SettingsPickerRow(title: FL("收尾处理"), selection: Binding(get: { system.preferences.finishAction }, set: { v in system.update { $0.finishAction = v } }), items: [
                            (FlayerSystemCommandService.FinishAction.none, FL("不处理")),
                            (FlayerSystemCommandService.FinishAction.exitAfterCurrent, FL("播放完当前后退出")),
                            (FlayerSystemCommandService.FinishAction.exitAfterAll, FL("播放完全部后退出")),
                            (FlayerSystemCommandService.FinishAction.powerAfterCurrent, FL("播放完当前后睡眠 / 关机")),
                            (FlayerSystemCommandService.FinishAction.powerAfterAll, FL("播放完全部后睡眠 / 关机")),
                        ])
                        SettingsPickerRow(title: FL("睡眠 / 关机方式"), selection: Binding(get: { system.preferences.powerAction }, set: { v in system.update { $0.powerAction = v } }), items: [
                            (FlayerSystemCommandService.PowerAction.sleep, FL("睡眠")),
                            (FlayerSystemCommandService.PowerAction.shutdown, FL("关机")),
                        ])
                    }
                    Toggle(FL("下次启动时记住收尾处理"), isOn: Binding(get: { system.preferences.rememberFinishAction }, set: { v in system.update { $0.rememberFinishAction = v } }))
                    Toggle(FL("列表播放完后关闭媒体"), isOn: Binding(get: { system.preferences.closeAtEnd }, set: { v in system.update { $0.closeAtEnd = v } }))
                    SettingsNote(text: FL("睡眠和关机前都有 30 秒可取消的倒计时；关机需要在“隐私与安全性 › 自动化”允许控制 System Events。"))
                }
                Section(FL("播放行为")) {
                    FlayerArrangementGroup {
                        Toggle(FL("播放视频时阻止屏幕保护与显示器睡眠"), isOn: Binding(get: { system.preferences.preventScreensaver }, set: { v in system.update { $0.preventScreensaver = v } }))
                        Self.similarFilesRow(selection: Binding(get: { system.preferences.similarFiles }, set: { v in
                            system.update { $0.similarFiles = v }; session.controller.configuration.similarFiles = v }))
                        Toggle(FL("自动跳过片头、片尾、预告等章节"), isOn: Binding(get: { system.preferences.skipChapters }, set: { v in system.update { $0.skipChapters = v } }))
                        Toggle(FL("按关键帧快速定位（更快但不精确）"), isOn: Binding(get: { system.preferences.keyframeSeek }, set: { v in system.update { $0.keyframeSeek = v } }))
                    }
                }
                SeamlessPlaybackSettingsSection(session: session, system: system, playlist: session.controller.playlist)
            }
        }
    }

    static func similarFilesRow(selection: Binding<SimilarFilesPolicy>) -> some View {
        SettingsPickerRow(title: FL("打开单个文件时"), selection: selection, items: [
            (SimilarFilesPolicy.selected, FL("只打开选定的文件")),
            (SimilarFilesPolicy.similar, FL("同时打开相似文件（同一剧集）")),
            (SimilarFilesPolicy.all, FL("同时打开文件夹中全部文件")),
        ], inlineGap: SettingsPickerMetrics.wideValueInlineGap)
    }
}

// MARK: - 解码与内核

struct EngineSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared

    var body: some View {
        Form {
            Section(FL("播放内核")) {
                SettingsPickerRow(title: FL("默认内核"), selection: $store.value.defaultEngine, items: [
                    ("auto", FL("自动（推荐）")),
                    ("mpv", FL("mpv（libmpv + VideoToolbox）")),
                    ("avfoundation", FL("AVFoundation（系统）")),
                ], caption: FL("自动：本机可硬解的 HDR 与杜比视界 MP4/MOV 使用系统内核（AVFoundation）输出 HDR，其余使用 mpv。下次打开媒体时生效。"))
            }
            Section(FL("解码")) {
                Toggle(isOn: $store.value.hardwareDecoding) {
                    Text(FL("硬件解码（VideoToolbox）"))
                    Text(FL("关闭后使用软件解码，兼容性更好但更耗电。打开下一个媒体时生效，无需重启。")).settingsExplanation("engine.hardware")
                }
                SettingsPickerRow(label: FL("画质预设"), selection: $store.value.videoQuality, items: [
                    ("high", FL("画质优先（默认）")),
                    ("balanced", FL("均衡")),
                    ("fast", FL("性能优先")),
                ]) {
                    SettingsHelpLabel(FL("画质预设"), help: SettingsHelpText.qualityPresetScaling, SettingsHelpText.qualityPresetCeiling)
                }
            }
            PictureEffectSettingsSection(session: session, store: store)
            ShaderChainSettingsSection(session: session, store: store)
        }
    }
}

/// The EDR headroom of the screen the window is on.
private struct HDRDisplayNote: View {
    var body: some View {
        let display = HDRDisplayCapability.current(for: NSApp.keyWindow?.screen)
        if display.supportsEDR {
            SettingsNote(text: FL("当前屏幕 EDR 余量 \(FlayerL10n.decimal("%.1f", display.potentialHeadroom))×，HDR 可原生显示。"))
        } else {
            SettingsNote(text: FL("当前屏幕不支持 EDR，HDR 将映射到 SDR。"))
        }
    }
}

// MARK: - 画面

struct VideoSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared

    var body: some View {
        Form {
            if let error = store.lastApplyError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning)
                }
            }
            Section(FL("反交错")) {
                SettingsPickerRow(title: FL("反交错"), selection: $store.value.deinterlace, items: [
                    (AdvancedDeinterlaceMode.off, FL("关闭")),
                    (AdvancedDeinterlaceMode.automatic, FL("自动（隔行素材）")),
                    (AdvancedDeinterlaceMode.on, FL("始终开启")),
                ])
            }
            Section(FL("插帧（显示重采样）")) {
                Toggle(isOn: $store.value.interpolation.enabled) {
                    SettingsHelpLabel(FL("平滑运动插帧"), help: SettingsHelpText.interpolation)
                }
                SettingsPickerRow(title: FL("时域缩放"), selection: $store.value.interpolation.scaler, items: [
                    (AdvancedTemporalScaler.oversample, FL("Oversample（推荐）")),
                    (AdvancedTemporalScaler.linear, "Linear"),
                    (AdvancedTemporalScaler.mitchell, "Mitchell"),
                ])
                .disabled(!store.value.interpolation.enabled)
            }
            Section(FL("色彩与 HDR")) {
                Toggle(FL("HDR 原生显示（EDR）"), isOn: $store.value.hdrNativeDisplay)
                Toggle(FL("mpv 内核 EDR 输出（实验，重启后生效）"), isOn: $store.value.mpvEDROutput)
                HDRDisplayNote()
                FlayerArrangementGroup {
                    SettingsPickerRow(title: FL("色调映射"), selection: $store.value.toneMapping, items: [
                        (AdvancedToneMapping.automatic, FL("自动")),
                        (AdvancedToneMapping.bt2390, "BT.2390"),
                        (AdvancedToneMapping.hable, "Hable"),
                        (AdvancedToneMapping.mobius, "Mobius"),
                        (AdvancedToneMapping.reinhard, "Reinhard"),
                        (AdvancedToneMapping.clip, "Clip"),
                    ])
                    SettingsPickerRow(title: FL("目标色域"), selection: $store.value.targetPrimaries, items: [
                        (AdvancedTargetPrimaries.automatic, FL("自动")),
                        (AdvancedTargetPrimaries.bt709, "BT.709"),
                        (AdvancedTargetPrimaries.displayP3, "Display P3"),
                        (AdvancedTargetPrimaries.bt2020, "BT.2020"),
                    ])
                    SettingsPickerRow(title: FL("目标传递函数"), selection: $store.value.targetTransfer, items: [
                        (AdvancedTargetTransfer.automatic, FL("自动")),
                        (AdvancedTargetTransfer.bt1886, "BT.1886"),
                        (AdvancedTargetTransfer.srgb, "sRGB"),
                        (AdvancedTargetTransfer.linear, FL("线性")),
                    ])
                }
                Toggle(FL("指定目标峰值亮度"), isOn: Binding(get: { store.value.targetPeakNits != nil }, set: { store.value.targetPeakNits = $0 ? 500 : nil }))
                if store.value.targetPeakNits != nil {
                    SettingsSlider(title: FL("峰值亮度"), value: Binding(get: { store.value.targetPeakNits ?? 500 }, set: { store.value.targetPeakNits = $0 }),
                                   range: 100...2000, step: 50) { "\(Int($0)) nit" }
                }
                FlayerSettingsActionRow(title: FL("ICC 配置文件"),
                                        value: store.value.iccProfilePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? FL("未使用")) {
                    HStack {
                        SettingsButton(FL("选择…")) { chooseICC() }
                        if store.value.iccProfilePath != nil { SettingsButton(FL("清除")) { store.value.iccProfilePath = nil } }
                    }
                }
            }
            if let video = session.controller.commandRuntime?.videoService { VideoCommandSettingsSections(video: video) }
            SettingsNote(text: FL("画面设置在打开媒体后应用到 mpv 内核，并在切换文件时保留。"))
        }
    }

    private func chooseICC() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["icc", "icm"].compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = URL(fileURLWithPath: "/Library/ColorSync/Profiles")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PlaybackAdvancedMedia.validateICCProfile(url)
            store.value.iccProfilePath = url.path
        } catch {
            let alert = NSAlert(); alert.messageText = FL("无法使用这个 ICC 配置文件")
            alert.informativeText = (error as? FlayerError)?.message ?? error.localizedDescription
            alert.runModal()
        }
    }
}

// MARK: - 音频

struct AudioSettingsPane: View {
    let session: FlayerSession
    /// Where the surround state and the remembered devices come from: the running controller, or a stand-in (snapshots).
    let environment: AudioSettingsEnvironment
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var devices = FlayerLocal(FlayerAudioDevices.outputs())

    init(session: FlayerSession, environment: AudioSettingsEnvironment? = nil) {
        self.session = session
        self.environment = environment ?? .live(session: session)
    }

    var body: some View {
        Form {
            Section(FL("输出")) {
                SettingsPickerRow(title: FL("输出设备"), selection: Binding(get: { store.value.audio.outputDeviceUID ?? "" },
                                                                         set: { store.value.audio.outputDeviceUID = $0.isEmpty ? nil : $0 }),
                                  items: [("", FL("跟随系统"))] + devices.value.map { ($0.id, $0.name) })
                Toggle(FL("压缩音频直通（AC3 / DTS / TrueHD 交给外部解码器）"), isOn: $store.value.audio.passthrough)
                SettingsNote(text: FL("直通时无法使用音效、均衡器、变速保调和下方的音频处理。"))
            }
            AudioEffectsSettingsSection(store: store)
            AudioSurroundSettingsSection(store: store, status: environment.surround())
            AudioSystemSpatialSettingsSection(store: store)
            AudioRememberedDevicesSection(environment: environment)
            Section {
                SettingsPickerRow(title: FL("声道"), selection: $store.value.audioProcessing.channels, items: [
                    (AdvancedAudioChannels.automatic, FL("自动")),
                    (AdvancedAudioChannels.mono, FL("单声道")),
                    (AdvancedAudioChannels.stereo, FL("立体声")),
                    (AdvancedAudioChannels.leftToBoth, FL("左声道到双耳")),
                    (AdvancedAudioChannels.rightToBoth, FL("右声道到双耳")),
                    (AdvancedAudioChannels.swapStereo, FL("左右互换")),
                    (AdvancedAudioChannels.surround51, "5.1"),
                    (AdvancedAudioChannels.surround71, "7.1"),
                ])
                SettingsSlider(title: FL("左右平衡"), value: $store.value.audioProcessing.balance, range: -1...1, step: 0.05) { FlayerL10n.decimal("%+.2f", $0) }
                SettingsSlider(title: FL("立体声宽度"), value: $store.value.audioProcessing.stereoWidth, range: 0...2, step: 0.05) { FlayerL10n.decimal("%.2f×", $0) }
                SettingsSlider(title: FL("低音"), value: $store.value.audioProcessing.bassDB, range: -12...12, step: 0.5) { FlayerL10n.decimal("%+.1f dB", $0) }
                SettingsSlider(title: FL("高音"), value: $store.value.audioProcessing.trebleDB, range: -12...12, step: 0.5) { FlayerL10n.decimal("%+.1f dB", $0) }
                Toggle(FL("消除人声（中置声道）"), isOn: $store.value.audioProcessing.cancelCenter)
                Toggle(FL("软削波（防止爆音）"), isOn: $store.value.audioProcessing.softClip)
                Toggle(FL("动态压缩（夜间模式）"), isOn: Binding(get: { store.value.audioProcessing.compressor != nil },
                                                    set: { store.value.audioProcessing.compressor = $0 ? AdvancedAudioCompressor() : nil }))
                SettingsPickerRow(title: FL("回放增益"), selection: $store.value.audioProcessing.replayGain, items: [
                    (AdvancedReplayGain.off, FL("关闭")),
                    (AdvancedReplayGain.track, FL("按曲目")),
                    (AdvancedReplayGain.album, FL("按专辑")),
                ])
                SettingsButton(FL("恢复默认音频处理")) { store.value.audioProcessing = AdvancedAudioProcessingSettings() }
            } header: {
                Text(FL("音频处理"))
            } footer: {
                SettingsSectionFooter(id: "audio.processing") { SettingsNote(text: FL("这里的处理在任何音效模式下都生效。")) }
            }
            .disabled(store.value.audio.passthrough)
            if let video = session.controller.commandRuntime?.videoService { VisualizationSettingsSection(video: video) }
            if let error = store.lastApplyError { SettingsNote(text: error) }
        }
    }
}

// MARK: - 字幕

struct SubtitleSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    private let families = [FL("系统默认")] + NSFontManager.shared.availableFontFamilies

    var body: some View {
        Form {
            Section {
                SubtitleStylePreview(style: store.value.subtitleStyle).frame(height: FlayerMetrics.subtitlePreviewHeight).listRowInsets(EdgeInsets())
            }
            Section {
                Toggle(FL("文件没有默认字幕时自动选择字幕轨"), isOn: $store.value.autoSelectSubtitles)
                FlayerArrangementGroup {
                    let column: [(label: String, prompt: String?)] = [(FL("首选字幕语言"), nil), (FL("首选音轨语言"), nil)]
                    SettingsFieldRow(label: FL("首选字幕语言"), text: $store.value.subtitleLanguages, prompt: "zh, chi, en", column: column)
                    SettingsFieldRow(label: FL("首选音轨语言"), text: $store.value.audioLanguages, prompt: FL("ja, jpn（留空保持文件默认）"), column: column)
                }
            } header: {
                Text(FL("自动选择"))
            } footer: {
                SettingsSectionFooter(id: "subtitles.auto") {
                    SettingsNote(text: FL("按顺序匹配 ISO 639 语言代码，逗号分隔；手动选择的轨道不会被覆盖。"))
                    SettingsNote(text: FL("与视频同名、放在同一文件夹里的字幕文件总会自动载入。"))
                }
            }
            Section(FL("文字")) {
                SettingsPickerRow(title: FL("字体"), selection: Binding(get: { store.value.subtitleStyle.fontName ?? FL("系统默认") },
                                                                     set: { store.value.subtitleStyle.fontName = $0 == FL("系统默认") ? nil : $0 }),
                                  items: families.map { ($0, $0) })
                SettingsSlider(title: FL("字号（1080p）"), value: $store.value.subtitleStyle.fontSize, range: 20...100, step: 1) { "\(Int($0))" }
                SettingsRGBAColor(title: FL("文字颜色"), rgba: $store.value.subtitleStyle.textColorRGBA)
            }
            Section(FL("描边与背景")) {
                SettingsRGBAColor(title: FL("描边颜色"), rgba: $store.value.subtitleStyle.outlineColorRGBA)
                SettingsSlider(title: FL("描边宽度"), value: $store.value.subtitleStyle.outlineWidth, range: 0...8, step: 0.5) { FlayerL10n.decimal("%.1f", $0) }
                SettingsSlider(title: FL("阴影距离"), value: $store.value.subtitleStyle.shadowOffset, range: 0...6, step: 0.5) { FlayerL10n.decimal("%.1f", $0) }
                SettingsRGBAColor(title: FL("背景框"), rgba: $store.value.subtitleStyle.backgroundRGBA)
            }
            Section(FL("位置")) {
                SettingsSlider(title: FL("底部边距"), value: $store.value.subtitleStyle.bottomMarginPercent, range: 0...30, step: 0.5) { FlayerL10n.decimal("%.1f%%", $0) }
                Toggle(isOn: $store.value.subtitleStyle.overrideASS) {
                    SettingsHelpLabel(FL("用此样式覆盖 ASS/SSA 字幕自带样式"), help: SettingsHelpText.overrideASS)
                }
            }
            SettingsButton(FL("恢复默认样式")) { store.value.subtitleStyle = FlayerSubtitleStyle() }
            if let media = session.controller.commandRuntime?.mediaService { SubtitleRenderingSettingsSection(media: media) }
            if let video = session.controller.commandRuntime?.videoService { StereoSubtitleSettingsSection(video: video) }
            OnlineSubtitleSettingsSection()
        }
    }
}

struct SubtitleStylePreview: View {
    let style: FlayerSubtitleStyle

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Color(hex: 0x30405A), Color(hex: 0x121820)], startPoint: .top, endPoint: .bottom)
            let size = style.fontSize * 0.42
            let outline = Color(rgba: style.outlineColorRGBA)
            Text("字幕预览 Subtitle Preview")  // l10n-ignore
                .font(style.fontName.map { .custom($0, size: size) } ?? .system(size: size, weight: .semibold))
                .foregroundStyle(Color(rgba: style.textColorRGBA))
                .shadow(color: outline, radius: style.outlineWidth * 0.3)
                .shadow(color: outline, radius: style.outlineWidth * 0.3)
                .shadow(color: outline.opacity(0.9), radius: 0, x: style.shadowOffset * 0.6, y: style.shadowOffset * 0.6)
                .padding(.horizontal, FlayerMetrics.subtitlePreviewCuePaddingH).padding(.vertical, FlayerMetrics.subtitlePreviewCuePaddingV)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.previewCue, style: .continuous).fill(Color(rgba: style.backgroundRGBA)))
                .padding(.bottom, FlayerSpace.sm + FlayerMetrics.subtitlePreviewHeight * style.bottomMarginPercent / 100)
        }
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
            .strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.hairlineWidth))
    }
}

// MARK: - 字幕翻译

struct TranslationSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    @AppStorage("flayer.translate.engine") private var engine = "apple"
    @AppStorage("flayer.translate.target") private var target = "zh-Hans"
    @AppStorage("flayer.translate.deeplxEndpoint") private var endpoint = ""
    @StateObject private var token = FlayerLocal(DeepLXTokenInput())
    @StateObject private var status = FlayerLocal<String?>(nil)
    @StateObject private var newTerm = FlayerLocal(("", ""))
    private let languages: [(String, String)] = [("zh-Hans", "简体中文"), ("zh-Hant", "繁体中文"), ("en", FL("英语")), ("ja", FL("日语")), ("ko", FL("韩语")),  // l10n-ignore
                                                 ("fr", FL("法语")), ("de", FL("德语")), ("es", FL("西班牙语")), ("ru", FL("俄语")), ("pt", FL("葡萄牙语"))]

    var body: some View {
        Form {
            Section(FL("默认")) {
                FlayerArrangementGroup {
                    SettingsPickerRow(title: FL("翻译引擎"), selection: $engine, items: [
                        ("apple", FL("Apple 翻译（本机，离线）")),
                        ("deepLX", FL("DeepLX（自建或第三方服务）")),
                        ("openAICompatible", FL("OpenAI 兼容接口")),
                    ])
                    SettingsPickerRow(title: FL("目标语言"), selection: $target, items: languages.map { ($0.0, $0.1) })
                    SettingsPickerRow(title: FL("输出方式"), selection: $store.value.translationMode, items: [
                        (FlayerTranslationMode.bilingual, FL("双语（原文 + 译文）")),
                        (FlayerTranslationMode.translatedOnly, FL("仅译文")),
                    ])
                }
                Toggle(FL("缓存译文（重复翻译同一字幕时直接复用）"), isOn: $store.value.translationCache)
            }
            Section("DeepLX") {
                FlayerArrangementGroup {
                    SettingsFieldRow(label: FL("服务地址"), text: endpointField, prompt: "https://your-host/translate")
                    SettingsFieldRow(label: FL("访问令牌（可选，保存在钥匙串）"), text: $token.value.deepLXTokenText(for: endpoint), isSecure: true)
                }
                FlayerFlowLayout(spacing: FlayerSpace.sm) {
                    SettingsButton(FL("保存令牌")) { saveToken() }.disabled(deepLXEndpoint == nil || token.value.typedToken(for: endpoint) == nil)
                    SettingsButton(FL("清除令牌")) { clearToken() }.disabled(deepLXEndpoint == nil)
                    SettingsButton(FL("测试连接")) { test() }.disabled(deepLXEndpoint == nil)
                    if let text = status.value { Text(text).settingsCaption() }
                }
            }
            OpenAICompatibleSettingsSection(session: session)
            Section(FL("双语排版（保留原字幕样式）")) {
                SettingsPickerRow(title: FL("译文位置"), selection: $store.value.translatedPosition, items: [
                    ("below", FL("原文下方")),
                    ("above", FL("原文上方")),
                ])
                SettingsSlider(title: FL("译文字号比例"), value: $store.value.translatedScale, range: 0.5...1.5, step: 0.05) { FlayerL10n.percent($0) }
                Toggle(FL("译文使用单独颜色"), isOn: Binding(get: { store.value.translatedColorRGBA != nil }, set: { store.value.translatedColorRGBA = $0 ? 0xFFD780FF : nil }))
                if store.value.translatedColorRGBA != nil {
                    SettingsRGBAColor(title: FL("译文颜色"), rgba: Binding(get: { store.value.translatedColorRGBA ?? 0xFFFFFFFF }, set: { store.value.translatedColorRGBA = $0 }))
                }
                SettingsFieldRow(label: FL("译文字体（留空沿用原样式）"), text: Binding(get: { store.value.translatedFontName ?? "" }, set: { store.value.translatedFontName = $0.isEmpty ? nil : $0 }))
            }
            Section(FL("术语表")) {
                ForEach(Array(store.value.glossary.enumerated()), id: \.offset) { index, entry in
                    HStack {
                        Text(entry.source); Image(systemName: "arrow.right").foregroundStyle(FlayerPalette.textSecondary); Text(entry.target)
                        Spacer()
                        FlayerIconButton(symbol: "minus.circle", label: FL("移除"), size: FlayerMetrics.rowButton) { store.value.glossary.remove(at: index) }
                    }
                }
                SettingsGlossaryAddRow(source: $newTerm.value.0, target: $newTerm.value.1) {
                    let (source, target) = (newTerm.value.0.trimmingCharacters(in: .whitespaces), newTerm.value.1.trimmingCharacters(in: .whitespaces))
                    guard !source.isEmpty, !target.isEmpty else { return }
                    store.value.glossary.append(SubtitleGlossaryEntry(source: source, target: target))
                    newTerm.value = ("", "")
                }
            }
        }
        .onAppear { refreshToken() }
        .onChange(of: endpoint) {
            if token.value.address != endpoint { endpointChanged() }
        }
    }

    private var deepLXEndpoint: URL? { DeepLXConfiguration.validatedEndpoint(endpoint) }
    private var endpointField: Binding<String> {
        Binding(get: { endpoint }, set: { address in
            guard address != endpoint else { return }
            endpoint = address
            endpointChanged()
        })
    }

    private func endpointChanged() {
        status.value = nil
        token.value.updateAddress(endpoint, service: session.controller.translationService)
    }

    private func refreshToken() {
        token.value = DeepLXTokenInput(address: endpoint, service: session.controller.translationService)
    }

    private func saveToken() {
        guard !FlayerUITestEnvironment.requested else { status.value = FL("GUI 隔离验收不写入真实服务凭据"); return }
        guard let url = deepLXEndpoint, let account = DeepLXConfiguration.tokenAccount(for: url),
              let draft = token.value.typedToken(for: endpoint) else { return }
        do {
            try session.controller.translationService.saveDeepLXToken(draft, account: account)
            refreshToken()
            status.value = FL("令牌已保存到钥匙串")
        } catch { status.value = FL("保存失败：\(FlayerTranslationController.flayerError(error).message)") }
    }

    private func clearToken() {
        guard !FlayerUITestEnvironment.requested else { status.value = FL("GUI 隔离验收不移除真实服务凭据"); return }
        guard let url = deepLXEndpoint, let account = DeepLXConfiguration.tokenAccount(for: url) else { return }
        do {
            try session.controller.translationService.saveDeepLXToken(nil, account: account)
            refreshToken()
            status.value = FL("令牌已清除")
        } catch { status.value = FL("清除失败：\(FlayerTranslationController.flayerError(error).message)") }
    }

    private func test() {
        guard !FlayerUITestEnvironment.requested else { status.value = FL("GUI 隔离验收尚未配置真实服务凭据"); return }
        guard let url = deepLXEndpoint, let account = DeepLXConfiguration.tokenAccount(for: url) else { return }
        let address = endpoint
        status.value = FL("正在测试…")
        Task { @MainActor in
            do {
                try await session.controller.translationService.testDeepLX(endpoint: url, tokenAccount: account)
                guard endpoint == address else { return }
                status.value = FL("连接正常")
            } catch {
                guard endpoint == address else { return }
                status.value = FL("连接失败：\(FlayerTranslationController.flayerError(error).message)")
            }
        }
    }
}

// MARK: - 直播

struct LiveSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var cleared = FlayerLocal<Set<String>>([])

    /// The note under 网页视频默认清晰度; it names the Inspector tab that lists the qualities.
    static var webVideoQualityNote: String {
        FL("YouTube、B 站视频等网页视频从这一档起播，没有这一档时用较低的一档。播放中可在控制栏中央或检查器的“画面”页切换清晰度，本次运行期间后续视频沿用所选清晰度。")
    }

    var body: some View {
        Form {
            Section(FL("画质与线路")) {
                FlayerArrangementGroup {
                    SettingsPickerRow(label: FL("默认画质"), selection: $store.value.livePolicy, items: [
                        ("best", FL("最佳（自动选择最高可流畅播放的画质）")),
                        ("1080", FL("最高 1080p")),
                        ("720", FL("最高 720p")),
                        ("480", FL("最高 480p")),
                        ("dataSaver", FL("省流量")),
                    ]) {
                        SettingsHelpLabel(FL("默认画质"), help: SettingsHelpText.liveQuality)
                    }
                    SettingsPickerRow(label: FL("网页视频默认清晰度"), selection: $store.value.webVideoQuality,
                                      items: [("best", FL("最高"))] + ["2160", "1440", "1080", "720", "480"].map { ($0, $0 + "p") }) {
                        SettingsHelpLabel(FL("网页视频默认清晰度"), help: SettingsHelpText.webVideoQuality)
                    }
                }
                Toggle(FL("优先先进编码（HEVC/AV1，需硬解）"), isOn: $store.value.livePreferModernCodec)
                SettingsNote(text: FL("同一画质有多种编码时，优先选择本机可硬件解码的 HEVC 或 AV1；关闭后优先 H.264。下次打开直播或网页视频时生效。"))
            }
            Section(FL("弹幕")) {
                Toggle(FL("显示弹幕"), isOn: $store.value.danmakuEnabled)
                SettingsSlider(title: FL("不透明度"), value: $store.value.danmakuOpacity, range: 0.2...1, step: 0.05) { FlayerL10n.percent($0) }
                SettingsSlider(title: FL("速度"), value: $store.value.danmakuSpeed, range: 0.5...2, step: 0.1) { FlayerL10n.decimal("%.1f×", $0) }
                SettingsSlider(title: FL("显示区域"), value: $store.value.danmakuArea, range: 0.1...1, step: 0.05) { FlayerL10n.percent($0) }
                SettingsSlider(title: FL("字号"), value: $store.value.danmakuFontScale, range: 0.6...1.6, step: 0.05) { FlayerL10n.percent($0) }
                SettingsSlider(title: FL("密度"), value: $store.value.danmakuDensity, range: 0.2...1, step: 0.05) { FlayerL10n.percent($0) }
                SettingsFieldRow(label: FL("屏蔽词"), text: $store.value.danmakuBlockList, prompt: FL("逗号或换行分隔；整行写成 /正则/ 按正则匹配"), lines: 2...5)
                if !FlayerDanmakuFilter(store.value.danmakuBlockList).invalidPatterns.isEmpty {
                    SettingsNote(text: FL("无法识别的正则：") + FlayerDanmakuFilter(store.value.danmakuBlockList).invalidPatterns.joined(separator: "  "))
                }
                SettingsNote(text: FL("本地弹幕文件（B 站 XML、ASS）可在“文件 › 加载弹幕文件…”中打开。"))
            }
            Section(FL("直播浏览器登录数据")) {
                SettingsNote(text: FL("每个平台使用独立的网页数据。在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”，可从浏览器登录这些平台。清除后需要重新登录该平台。"))
                ForEach(session.liveDetector.supportedPlatforms, id: \.id) { platform in
                    FlayerSettingsActionRow(title: platform.displayName, brandHex: platform.brandColorHex) {
                        if cleared.value.contains(platform.id) {
                            Text(FL("已清除")).foregroundStyle(FlayerPalette.textSecondary)
                        } else {
                            SettingsButton(FL("清除")) {
                                Task { @MainActor in
                                    await session.controller.liveBrowserSessions.clear(platformID: platform.id)
                                    cleared.value.insert(platform.id)
                                }
                            }
                        }
                    }
                }
                SettingsButton(FL("打开直播浏览器…")) { LiveBrowserWindowController.show(session: session) }
            }
            ComponentStatusSection(session: session)
        }
    }
}

// MARK: - 播放列表与媒体库

struct LibrarySettingsPane: View {
    let session: FlayerSession
    @Bindable private var ui: FlayerUIState
    @StateObject private var note = FlayerLocal<String?>(nil)

    init(session: FlayerSession) { self.session = session; ui = session.ui }

    var body: some View {
        Form {
            Section(FL("播放列表")) {
                SettingsPickerRow(title: FL("显示样式"), selection: $ui.options.playlistStyle,
                                  items: [(0, FL("列表（推荐）"))] + (2...7).map { ($0, FL("缩略图 + \($0) 行信息")) })
                Toggle(FL("使用 16:9 缩略图"), isOn: $ui.options.playlistWideThumbnails)
            }
            QuickSearchSettingsSection(ui: ui)
            Section(FL("历史与缓存")) {
                FlayerSettingsActionRow(title: FL("播放历史")) {
                    SettingsButton(FL("清除播放历史…"), role: .destructive) { clearHistory() }
                }
                FlayerSettingsActionRow(title: FL("缩略图缓存")) {
                    SettingsButton(FL("清除缩略图缓存")) {
                        switch session.home.clearThumbnailCaches() {
                        case .success: note.value = FL("缩略图缓存已清除")
                        case .failure: note.value = FL("后端操作失败，请重试")
                        }
                    }
                }
                FlayerSettingsActionRow(title: FL("手动归类")) {
                    SettingsButton(FL("清除手动归类…"), role: .destructive) { clearManualPlacements() }
                }
                SettingsNote(text: FL("清除播放历史时会保留手动归类记录；清除手动归类会删除全部手动归类并恢复自动判断。"))
                if let text = note.value { SettingsNote(text: text) }
            }
            HandoffSettingsSection(session: session)
        }
    }

    private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = FL("清除全部播放历史？")
        alert.informativeText = FL("最近播放、播放位置、历史网址、预览缩略图、缓存的 AI 字幕和网络视频缓存都会被删除，收藏夹和书签保留。此操作无法撤销。")
        alert.addButton(withTitle: FL("清除")); alert.addButton(withTitle: FL("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        switch session.home.clearPlayHistory() {
        case .databaseUnavailable, .transactionFailed: note.value = FL("播放记录未清除，请重试。")
        case .offlineIndexUnreadable(let failures):
            note.value = failures.isEmpty
                ? FL("播放记录已清除。离线索引无法读取，已保留可能有离线副本的条目。")
                : FL("播放记录已清除。离线索引无法读取，已保留可能有离线副本的条目；部分缓存未清除。")
        case .partial: note.value = FL("播放记录已清除，但部分缓存未清除，请重试。")
        case .committed: note.value = FL("播放记录已清除，已请求清理后台缓存。")
        }
    }

    private func clearManualPlacements() {
        let alert = NSAlert()
        alert.messageText = FL("清除全部手动归类？")
        alert.informativeText = FL("所有手动归类以及手动匹配的特别篇与电影记录都会被删除，并将恢复自动判断。此操作无法撤销。")
        alert.addButton(withTitle: FL("清除")); alert.addButton(withTitle: FL("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        switch session.home.clearManualPlacements() {
        case .success(let removed):
            note.value = removed == 0 ? FL("没有手动归类记录") : FL("手动归类已清除")
        case .failure:
            note.value = FL("无法清除手动归类")
        }
    }
}

// MARK: - 截图与录制

struct CaptureSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared

    var body: some View {
        Form {
            if let system = session.controller.commandRuntime?.systemService {
                CaptureFolderSection(system: system, kind: .image, title: FL("截图"))
                Section(FL("截图选项")) {
                    Toggle(FL("文件名包含当前日期时间"), isOn: binding(system, \.imageNameDateTime))
                    Toggle(FL("文件名包含播放时间"), isOn: binding(system, \.imageNamePlaybackTime))
                    Toggle(FL("截图包含字幕"), isOn: binding(system, \.imageIncludeSubtitles))
                    Toggle(FL("按调整后的比例保存（关闭则保存编码原始像素）"), isOn: binding(system, \.imageCorrectAspect))
                    Toggle(FL("同时拷贝到剪贴板"), isOn: $store.value.snapshotCopyToPasteboard)
                }
                CaptureFolderSection(system: system, kind: .video, title: FL("视频录制"))
                CaptureFolderSection(system: system, kind: .audio, title: FL("声音录制"))
            } else {
                SettingsNote(text: FL("捕获服务尚未连接。"))
            }
        }
    }

    private func binding(_ system: FlayerSystemCommandService, _ key: WritableKeyPath<FlayerSystemCommandService.Preferences, Bool>) -> Binding<Bool> {
        Binding(get: { system.preferences[keyPath: key] }, set: { value in system.update { $0[keyPath: key] = value } })
    }
}

/// The location row of a capture card (截图 / 视频录制 / 声音录制): the pill buttons keep their natural width, and the path
/// takes any squeeze on one line, truncated in the middle, with the full path in the tooltip (rule D14).
struct CaptureLocationRow: View {
    let path: String
    var canReset = false
    let choose: () -> Void
    let open: () -> Void
    var reset: () -> Void = {}
    @StateObject private var rowWidth = FlayerLocal<CGFloat>(0)

    var body: some View {
        let label = FL("保存位置")
        let labelWidth = ceil((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width)
        let availableRowWidth: CGFloat? = rowWidth.value > 0 ? rowWidth.value : nil
        let idealCap: CGFloat? = rowWidth.value > 0 ? max(0, rowWidth.value - labelWidth - 28) : nil
        FolderPathRow(label: label, probe: "capture.label",
                      oneLine: CaptureLocationTrailingLayout(spacing: FlayerSpace.sm, idealCap: idealCap, availableRowWidth: availableRowWidth)) {
            Text(verbatim: path)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(FlayerPalette.textSecondary)
                .flayerFullText(path)
                .flayerLayoutProbe("capture.path")
            SettingsButton(FL("选择…"), action: choose).flayerLayoutProbe("capture.choose")
            SettingsButton(FL("打开"), action: open).flayerLayoutProbe("capture.open")
            if canReset {
                SettingsButton(FL("恢复默认"), action: reset).flayerLayoutProbe("capture.reset")
            }
        }
        .background(GeometryReader { proxy in Color.clear.preference(key: CaptureLocationRowWidthKey.self, value: proxy.size.width) })
        .onPreferenceChange(CaptureLocationRowWidthKey.self) { width in
            if rowWidth.value != width { rowWidth.value = width }
        }
    }
}

/// A folder row: the label, then the path and its buttons, on one centre line and with the space of the shared rows around them.
/// When the path would get less than `settingsFolderPathMinWidth`, the buttons go under the label and the path.
/// Not `FlayerSettingsActionRow`, whose value cannot give way (rule D14), and not `LabeledContent`, which sets the buttons off centre.
struct FolderPathRow<Trailing: View>: View {
    let label: String
    /// Names the label for layout tests.
    let probe: String
    /// Places the path and the buttons when the row has one line.
    var oneLine = CaptureLocationTrailingLayout()
    /// The path first, then the buttons, each a view of its own.
    @ViewBuilder var trailing: Trailing

    var body: some View {
        FolderPathRowLayout(oneLine: oneLine) {
            Text(verbatim: label).roomFormTitle().flayerLayoutProbe(probe)
            trailing
        }
        .flayerLayoutProbe(probe + ".row")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: label))
    }
}

/// Subview 0 is the label, subview 1 the path, the rest the buttons. One line: the label at the leading edge, `oneLine` for the
/// others at the trailing edge, all centred. Otherwise the label and the path share a line, and the buttons follow at the
/// trailing edge, on as many lines as they need. An unbounded offer gets the natural width of one line, never an infinite one.
private struct FolderPathRowLayout: Layout {
    let oneLine: CaptureLocationTrailingLayout

    private struct FolderPathTwoLines {
        var label: CGSize, path: CGSize, buttons: [CGSize], lines: [Range<Int>], firstHeight: CGFloat, size: CGSize
    }

    /// The two-line form in `width`, or nil when everything fits on one.
    private func stacked(width: CGFloat?, subviews: Subviews) -> FolderPathTwoLines? {
        guard let width, width.isFinite else { return nil }
        let label = subviews[0].sizeThatFits(.unspecified)
        let buttons = subviews.dropFirst(2).map { $0.sizeThatFits(.unspecified) }
        let widths = buttons.map(\.width)
        let pathNatural = subviews[1].sizeThatFits(.unspecified).width
        let oneLineWidth = label.width + min(pathNatural, FlayerMetrics.settingsFolderPathMinWidth)
            + widths.reduce(0, +) + CGFloat(widths.count + 1) * oneLine.spacing
        guard oneLineWidth > width else { return nil }
        let pathRoom = max(width - label.width - oneLine.spacing, 0)
        var path = subviews[1].sizeThatFits(ProposedViewSize(width: pathRoom, height: nil))
        path.width = min(path.width, pathRoom)
        let lines = FlayerFlowLayout.breakLines(widths: widths, available: width, spacing: oneLine.spacing)
        let firstHeight = max(label.height, path.height)
        let buttonsHeight = lines.reduce(0) { $0 + (buttons[$1].map(\.height).max() ?? 0) + FlayerSpace.xs }
        return FolderPathTwoLines(label: label, path: path, buttons: buttons, lines: lines, firstHeight: firstHeight,
                       size: CGSize(width: max(width, label.width, widths.max() ?? 0), height: firstHeight + buttonsHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let form = stacked(width: proposal.width, subviews: subviews) { return form.size }
        let label = subviews[0].sizeThatFits(.unspecified)
        let left = proposal.width.map { max($0 - label.width - oneLine.spacing, 0) }
        var none: Void = ()
        let trailing = oneLine.sizeThatFits(proposal: ProposedViewSize(width: left, height: nil), subviews: subviews.dropFirst(), cache: &none)
        let natural = label.width + oneLine.spacing + trailing.width
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: offered ?? natural, height: max(label.height, trailing.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let form = stacked(width: bounds.width, subviews: subviews) else {
            let label = subviews[0].sizeThatFits(.unspecified)
            let left = max(bounds.width - label.width - oneLine.spacing, 0)
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(label))
            var none: Void = ()
            oneLine.placeSubviews(in: CGRect(x: bounds.maxX - left, y: bounds.minY, width: left, height: bounds.height),
                                  proposal: ProposedViewSize(width: left, height: nil), subviews: subviews.dropFirst(), cache: &none)
            return
        }
        let firstCentre = bounds.minY + form.firstHeight / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: firstCentre), anchor: .leading, proposal: ProposedViewSize(form.label))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: firstCentre), anchor: .trailing, proposal: ProposedViewSize(form.path))
        var y = bounds.minY + form.firstHeight + FlayerSpace.xs
        for line in form.lines {
            let height = form.buttons[line].map(\.height).max() ?? 0
            var x = bounds.maxX
            for index in line.reversed() {
                x -= form.buttons[index].width
                subviews[index + 2].place(at: CGPoint(x: x, y: y + height / 2), anchor: .leading, proposal: ProposedViewSize(form.buttons[index]))
                x -= oneLine.spacing
            }
            y += height + FlayerSpace.xs
        }
    }
}

private struct CaptureLocationRowWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Trailing content of `CaptureLocationRow`: subview 0 is the middle-truncated path; the remaining subviews are the pill buttons,
/// which always keep their ideal width while the path takes any horizontal squeeze inside `LabeledContent` without wrapping the row.
struct CaptureLocationTrailingLayout: Layout {
    var spacing: CGFloat = FlayerSpace.sm
    var idealCap: CGFloat? = nil
    var availableRowWidth: CGFloat? = nil

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let pathView = subviews.first else { return .zero }
        let buttonSizes = subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }
        let buttonsWidth = buttonSizes.reduce(0) { $0 + $1.width } + CGFloat(max(buttonSizes.count - 1, 0)) * spacing
        let buttonsHeight = buttonSizes.map(\.height).max() ?? 0
        let idealPath = pathView.sizeThatFits(.unspecified)
        let height = max(idealPath.height, buttonsHeight)
        let fullIdealWidth = idealPath.width + (buttonSizes.isEmpty ? 0 : spacing) + buttonsWidth
        let cappedButtons = availableRowWidth.map { min(buttonsWidth, $0) } ?? buttonsWidth
        guard let proposedWidth = proposal.width else {
            let capped = idealCap.map { min(fullIdealWidth, max(cappedButtons, $0)) }
                ?? availableRowWidth.map { min(fullIdealWidth, max(cappedButtons, $0)) }
                ?? fullIdealWidth
            return CGSize(width: capped, height: height)
        }
        if !proposedWidth.isFinite {
            let maxNatural = availableRowWidth.map { min(fullIdealWidth, max(cappedButtons, $0)) }
                ?? idealCap.map { min(fullIdealWidth, max(cappedButtons, $0)) }
                ?? fullIdealWidth
            return CGSize(width: maxNatural, height: height)
        }
        if proposedWidth <= 0 {
            return CGSize(width: cappedButtons, height: height)
        }
        let roomForPath = max(0, proposedWidth - buttonsWidth - (buttonSizes.isEmpty ? 0 : spacing))
        let pathSize = roomForPath > 0
            ? pathView.sizeThatFits(ProposedViewSize(width: roomForPath, height: proposal.height))
            : .zero
        let usedPathWidth = min(idealPath.width, min(roomForPath, pathSize.width))
        let usedWidth = buttonsWidth + (usedPathWidth > 0 && !buttonSizes.isEmpty ? spacing + usedPathWidth : (buttonSizes.isEmpty ? usedPathWidth : 0))
        let cappedUsed = availableRowWidth.map { min(usedWidth, max(cappedButtons, $0)) } ?? usedWidth
        return CGSize(width: max(cappedButtons, min(proposedWidth, cappedUsed)), height: max(pathSize.height, buttonsHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let pathView = subviews.first else { return }
        let buttons = Array(subviews.dropFirst())
        let buttonSizes = buttons.map { $0.sizeThatFits(.unspecified) }
        var x = bounds.maxX
        for (button, size) in zip(buttons, buttonSizes).reversed() {
            x -= size.width
            button.place(at: CGPoint(x: x, y: bounds.midY - size.height / 2), proposal: ProposedViewSize(size))
            x -= spacing
        }
        let rightLimit = buttons.isEmpty ? bounds.maxX : x
        let roomForPath = max(0, rightLimit - bounds.minX)
        guard roomForPath > 0 else {
            pathView.place(at: CGPoint(x: bounds.minX, y: bounds.midY), proposal: ProposedViewSize(width: 0, height: 0))
            return
        }
        let idealPath = pathView.sizeThatFits(.unspecified)
        let pathWidth = min(idealPath.width, roomForPath)
        let pathSize = pathView.sizeThatFits(ProposedViewSize(width: pathWidth, height: bounds.height))
        let clampedWidth = min(pathWidth, pathSize.width)
        pathView.place(at: CGPoint(x: max(bounds.minX, rightLimit - clampedWidth), y: bounds.midY - pathSize.height / 2),
                       proposal: ProposedViewSize(width: pathWidth, height: pathSize.height))
    }
}

private struct CaptureFolderSection: View {
    let system: FlayerSystemCommandService
    let kind: FlayerSystemCommandService.CaptureKind
    let title: String

    var body: some View {
        let folder = system.captureFolder(kind)
        let abbreviated = (folder.path as NSString).abbreviatingWithTildeInPath
        Section(title) {
            CaptureLocationRow(path: abbreviated, canReset: configured != nil, choose: { choose() }, open: {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(folder)
            }, reset: {
                system.setCaptureFolder(kind, nil)
            })
            Toggle(FL("条件允许时保存到正在播放的文件所在文件夹"), isOn: Binding(get: { inPlayFolder }, set: { value in
                system.update {
                    switch kind {
                    case .image: $0.imageInPlayFolder = value
                    case .video: $0.videoInPlayFolder = value
                    case .audio: $0.audioInPlayFolder = value
                    }
                }
            }))
        }
    }

    private var configured: String? {
        switch kind {
        case .image: return system.preferences.imageFolder
        case .video: return system.preferences.videoFolder
        case .audio: return system.preferences.audioFolder
        }
    }

    private var inPlayFolder: Bool {
        switch kind {
        case .image: return system.preferences.imageInPlayFolder
        case .video: return system.preferences.videoInPlayFolder
        case .audio: return system.preferences.audioInPlayFolder
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = system.captureFolder(kind)
        if panel.runModal() == .OK, let url = panel.url { system.setCaptureFolder(kind, url) }
    }
}

// MARK: - 网络

struct NetworkSettingsPane: View {
    let session: FlayerSession
    /// Snapshots and tests: stand-in usage provider so fixtures never read a real cache folder.
    var cacheEnvironment: RemoteCacheSettingsEnvironment? = nil
    @Bindable private var store = FlayerPreferencesStore.shared

    var body: some View {
        Form {
            Section(FL("代理")) {
                SettingsFieldRow(label: FL("HTTP 代理"), text: $store.value.httpProxy, prompt: "http://127.0.0.1:7890")
                SettingsNote(text: FL("用于网络媒体连接（HTTP / HLS / DASH，含解析后的直播流）。直播网页解析与在线服务跟随系统设置中的代理。留空表示不使用。"))
            }
            RemoteCacheSettingsSection(session: session, environment: cacheEnvironment)
            NASSettingsSection()
            Section(FL("说明")) {
                SettingsNote(text: FL("直播和网页解析按平台自动设置请求头；只有在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”时，Flayer 才读取浏览器。不绕过登录、付费或 DRM。"))
            }
        }
    }
}

// MARK: - 外观与 OSD

struct AppearanceSettingsPane: View {
    let session: FlayerSession
    @Bindable private var ui: FlayerUIState
    @Bindable private var store = FlayerPreferencesStore.shared

    init(session: FlayerSession) { self.session = session; ui = session.ui }

    var body: some View {
        Form {
            Section(FL("文字与键盘")) {
                // D2: the segmented control on the label's row, else a pop-up on the row, else the label above a full-width pop-up.
                SettingsChoiceRow(label: FL("界面文字大小"), selection: $store.value.interfaceTextSize,
                                  items: FlayerTextSize.allCases.map { ($0, $0.title) }) {
                    SettingsHelpLabel(FL("界面文字大小"), help: SettingsHelpText.interfaceTextSize)
                }
                LabeledContent {
                    Text(NSApp.isFullKeyboardAccessEnabled ? FL("已开启") : FL("未开启（系统设置 › 键盘 › 键盘导航）")).foregroundStyle(FlayerPalette.textSecondary)
                } label: {
                    SettingsHelpLabel(FL("键盘导航"), help: SettingsHelpText.keyboardNavigation)
                }
            }
            Section(FL("播放界面")) {
                Toggle(FL("自动隐藏控制栏"), isOn: $ui.options.chromeAutoHide)
                Toggle(FL("播放时隐藏鼠标指针"), isOn: $ui.options.hideCursorWhilePlaying)
                Toggle(FL("全屏时给字幕和控制栏让出画面下方空间"), isOn: $ui.options.fullscreenKeepsVideoClear)
                Toggle(FL("纯音频时仍显示视频界面（不显示封面背景）"), isOn: $ui.options.keepVideoInterfaceForAudio)
            }
            Section(FL("OSD 与信息")) {
                Toggle(FL("显示操作提示（OSD）"), isOn: $ui.options.osdMessages)
                Toggle(FL("显示播放信息面板"), isOn: $ui.options.playbackInfoOverlay)
                Toggle(FL("控制栏隐藏时显示时钟与进度"), isOn: $ui.options.briefInfo)
            }
            Section(FL("进度条")) {
                Toggle(FL("悬停时显示时间"), isOn: $ui.options.seekbarShowsTime)
                Toggle(FL("悬停时显示缩略图"), isOn: $ui.options.seekbarShowsThumbnail)
                Toggle(FL("显示章节与书签标记"), isOn: $ui.options.seekbarShowsMarkers)
            }
            Section(FL("窗口")) {
                SettingsPickerRow(title: FL("窗口置顶"), selection: Binding(get: { ui.options.topmost }, set: { ui.options.topmost = $0; session.onWindowCommand?(.applyTopmost) }), items: [
                    (FlayerTopmostMode.off, FL("从不")),
                    (FlayerTopmostMode.always, FL("总是")),
                    (FlayerTopmostMode.playing, FL("播放时")),
                    (FlayerTopmostMode.fullscreen, FL("全屏时")),
                ])
                SettingsSlider(title: FL("窗口不透明度"), value: Binding(get: { ui.options.windowOpacity }, set: { ui.options.windowOpacity = $0; session.onWindowCommand?(.applyOpacity) }),
                               range: 0.3...1, step: 0.05) { FlayerL10n.percent($0) }
            }
            Section(FL("简索")) {
                Toggle(FL("显示分类栏"), isOn: $ui.options.quickSearchLeftPane)
                Toggle(FL("显示预览栏"), isOn: $ui.options.quickSearchRightPane)
                Toggle(FL("大号列表项"), isOn: $ui.options.quickSearchLargeItems)
            }
        }
    }
}

// MARK: - 扩展

struct ExtensionsSettingsPane: View {
    let session: FlayerSession
    var whisperModels: WhisperModelListModel? = nil
    var bundledSubtitleKey: Bool = OnlineSubtitleSettingsKeyServices.isBundledBuild

    static var whisperAndSpeechNote: String {
        FL("Whisper 模型放在 ~/Library/Application Support/Flayer/Models；Apple 语音识别在本机运行。")
    }

    var body: some View {
        Form {
            Section(FL("在线字幕（OpenSubtitles）")) {
                let title = FL("搜索在线字幕")
                FlayerSettingsActionRow(title: title, customLabel: AnyView(
                    Text(verbatim: title).flayerLayoutProbe("osub.extensions.searchTitle:\(title)").accessibilityHidden(true))) {
                    SettingsButton(FL("打开…")) { FlayerOnlineSubtitlePanel.show(session: session) }
                }
                .flayerLayoutProbe("osub.extensions.search")
                if !bundledSubtitleKey {
                    SettingsNote(text: FL("需要你自己的 OpenSubtitles API Key，保存在钥匙串。"))
                        .flayerLayoutProbe("osub.extensions.sourceNote")
                }
            }
            Section(FL("AI 字幕识别")) {
                FlayerSettingsActionRow(title: FL("Whisper.cpp / Apple 语音识别")) { SettingsButton(FL("打开…")) { FlayerTranscriptionPanel.show(session: session) } }
                SettingsNote(text: Self.whisperAndSpeechNote)
            }
            WhisperModelsSettingsSection(model: whisperModels)
            Section(FL("弹弹play 弹幕")) {
                FlayerSettingsActionRow(title: FL("为本地动画匹配弹幕")) { SettingsButton(FL("打开…")) { FlayerDandanplayPanel.show(session: session) } }
                SettingsNote(text: FL("需要你自己的弹弹play 开放平台 AppId / AppSecret，保存在钥匙串。"))
            }
        }
    }
}

// MARK: - 高级与诊断

struct AdvancedSettingsPane: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var note = FlayerLocal<String?>(nil)

    var body: some View {
        Form {
            Section(FL("设置文件")) {
                FlayerSettingsActionRow(title: FL("导出 / 导入")) {
                    HStack {
                        SettingsButton(FL("导出…")) { exportPreferences() }
                        SettingsButton(FL("导入…")) { importPreferences() }
                    }
                }
                FlayerSettingsActionRow(title: FL("位置")) {
                    SettingsButton(FL("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([FlayerPreferencesStore.fileURL]) }
                }
                FlayerSettingsActionRow(title: FL("恢复")) {
                    SettingsButton(FL("全部恢复默认…"), role: .destructive) { reset() }
                }
                if let text = note.value { SettingsNote(text: text) }
            }
            Section(FL("诊断")) {
                LabeledContent(FL("版本"), value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? FL("开发版"))
                LabeledContent(FL("命令目录")) {
                    let entries = session.commandEntries
                    let usable = entries.filter { $0.availability.isUsable }.count
                    Text(FL("\(entries.count) 条 · 可用 \(usable) 条")).foregroundStyle(FlayerPalette.textSecondary)
                }
                LabeledContent(FL("当前内核"), value: session.model.media.map { $0.engine == .mpv ? "mpv · \($0.renderer)" : "AVFoundation" } ?? FL("未播放"))
            }
        }
    }

    private func exportPreferences() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FL("Flayer 设置.json")
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.export(to: url)
            try FlayerKeyBindings.shared.exportData().write(to: url.deletingPathExtension().appendingPathExtension("keys.json"), options: .atomic)
            note.value = FL("已导出设置和快捷键")
        } catch { note.value = FL("导出失败：\(error.localizedDescription)") }
    }

    private func importPreferences() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if url.lastPathComponent.hasSuffix(".keys.json") {
                try FlayerKeyBindings.shared.importData(Data(contentsOf: url))
                note.value = FL("已导入快捷键")
            } else {
                try store.importFile(url)
                note.value = FL("已导入设置")
            }
        } catch { note.value = FL("导入失败：文件不是有效的 Flayer 设置") }
    }

    private func reset() {
        let alert = NSAlert()
        alert.messageText = FL("将所有设置恢复为默认？")
        alert.informativeText = FL("快捷键、播放历史和收藏不受影响。")
        alert.addButton(withTitle: FL("恢复默认")); alert.addButton(withTitle: FL("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.reset()
        note.value = FL("已恢复默认设置")
    }
}
