import SwiftUI

/// A menu's closed state in the inspector (D4): the plate of the engine pop-up (`fillSubtle`, radius `control`, the height of a
/// segmented track), the current choice and a trailing chevron. `fills` lets the title use the whole width and take a second line before it is cut.
struct InspectorMenuLabel: View {
    let title: String
    var symbol: String? = nil
    var fills = false

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            if let symbol { Image(systemName: symbol).flayerFont(size: FlayerMetrics.inspectorStatusGlyph, weight: .semibold).foregroundStyle(FlayerPalette.textSecondary) }
            Text(title).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(fills ? 2 : 1)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).truncationMode(.tail)
            if fills { Spacer(minLength: 0) }
            Image(systemName: "chevron.up.chevron.down").font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                .foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, fills ? FlayerSpace.xs : 0)
        .frame(maxWidth: fills ? .infinity : nil, minHeight: FlayerFit.segmentedTrackHeight, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.fillSubtle))
        .contentShape(Rectangle())
    }
}

/// The inspector's 着色器 section: how picture effects are chosen, what is active and why. Every row is a form row
/// (label on the left, control on the right) so the section reads top to bottom; the chain editor and the preset
/// menu belong to custom mode.
struct PictureEffectInspectorSection: View {
    let session: FlayerSession
    @Bindable var store: FlayerPreferencesStore
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let effects = store.value.pictureEffects
        let video = session.controller.commandRuntime?.videoService
        let _ = video?.changes.count
        let supported = session.model.capabilities.supportsShaders
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            InspectorMenuRow(label: FL("画面效果"), title: effects.mode.title, symbol: "wand.and.stars") {
                ForEach(PictureEffectMode.allCases, id: \.self) { mode in
                    Button { store.value.pictureEffects.mode = mode } label: {
                        if mode == effects.mode { Label(mode.title, systemImage: "checkmark") } else { Text(mode.title) }
                    }
                }
            }
            InspectorStatusLine(text: Self.status(effects.mode, supported: supported, plan: video?.pictureEffects.statusLine))
            if effects.mode == .anime {
                InspectorMenuRow(label: FL("动画方案"), title: effects.animeChain.title, symbol: "sparkles.tv") {
                    ForEach(PictureEffectAnimeChain.allCases, id: \.self) { chain in
                        Button { store.value.pictureEffects.animeChain = chain } label: {
                            if chain == effects.animeChain { Label(chain.title, systemImage: "checkmark") } else { Text(chain.title) }
                        }
                    }
                }
            }
            if effects.mode == .sharp {
                FlayerFormRow(FL("锐化强度"), layout: .stacked) {
                    FlayerFittingSegmented(label: FL("锐化强度"), selection: Binding(get: { effects.sharpenLevel }, set: { store.value.pictureEffects.sharpenLevel = $0 }),
                                    items: ShaderSharpenLevel.allCases.map { FlayerSegmentItem(value: $0, title: $0.title) },
                                    compact: true)
                }
            }
            if effects.mode == .custom {
                if let video { InspectorShaderChainSummary(video: video) }
                // The two neighbouring menu rows decide together: both on their labels' rows or both stacked (review principle).
                FlayerArrangementGroup {
                    InspectorMenuRow(label: FL("预设"), title: FL("选择预设"), symbol: "wand.and.stars") {
                        Button(FL("关闭着色器")) { session.controller.setShaderPreset(nil) }
                        Divider()
                        ForEach(MPVShaderLibrary.presets) { preset in
                            Button(preset.name) { session.controller.setShaderPreset(preset) }
                        }
                    }
                    InspectorMenuRow(label: FL("着色器链"), title: FL("编辑着色器链"), symbol: "list.number") {
                        Button(FL("缩放前着色器…")) { session.perform(ShaderChainCommands.editPre) }
                        Button(FL("缩放后着色器…")) { session.perform(ShaderChainCommands.editPost) }
                    }
                }
                Text(FL("\(String(CompatibilityPack.expectedEffectCount)) 个移植着色器、mpv 生态放大算法，以及着色器文件夹中的 .glsl 文件"))
                    .flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(!supported)
    }

    /// What the "当前" line says: effects need mpv's GPU display, custom mode shows the chain below, the rest
    /// show the controller's explanation of its plan.
    static func status(_ mode: PictureEffectMode, supported: Bool, plan: String?) -> String {
        guard supported else { return FL("此内核不支持着色器") }
        switch mode {
        case .custom: return FL("自定义着色器链")
        default: return plan ?? FL("等待片源信息")
        }
    }
}

/// 设置 › 解码与内核 › 画面效果: the default mode, the battery limit and the remembered level reductions.
struct PictureEffectSettingsSection: View {
    let session: FlayerSession
    @Bindable var store: FlayerPreferencesStore

    var body: some View {
        let remembered = store.value.pictureEffects.learnedCeilings.count
        Section(FL("画面效果")) {
            Picker(FL("默认模式"), selection: $store.value.pictureEffects.mode) {
                ForEach(PictureEffectMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            Toggle(FL("使用电池时限制画面效果"), isOn: $store.value.pictureEffects.limitOnBattery)
            LabeledContent(FL("已记忆的降档")) {
                SettingsButton(FL("清除（\(remembered)）")) {
                    if let controller = session.controller.commandRuntime?.videoService?.pictureEffects { controller.clearLearnedCeilings() }
                    else { store.value.pictureEffects.learnedCeilings = [:]; store.value.pictureEffects.pendingCeilings = [:] }
                }
                .disabled(remembered == 0)
            }
            SettingsNote(text: FL("智能：按片源、画面放大倍数、电源与机器负载自动选择放大、去色带与动画效果。渲染跟不上时自动降一档，并记住这类片源。自定义使用下面的着色器链，选择预设或编辑着色器链会切换到自定义。"))
        }
    }
}
