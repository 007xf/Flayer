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
            VodAnime4KRowLive(session: session)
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
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    PlayerListTitle(FL("锐化强度"))
                    FlayerFittingSegmented(label: FL("锐化强度"), selection: Binding(get: { effects.sharpenLevel }, set: { store.value.pictureEffects.sharpenLevel = $0 }),
                                    items: ShaderSharpenLevel.allCases.map { FlayerSegmentItem(value: $0, title: $0.title) },
                                    compact: true)
                }
                .padding(.vertical, FlayerSpace.xs)
                .accessibilityElement(children: .contain)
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
            .roomPopUpValue()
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

struct VodAnime4KRowData: Equatable {
    let enabled: Bool
    let title: String
    let chainsEnabled: Bool
    let selected: PictureEffectAnimeChain?
    let note: String
}

enum VodAnime4KRules {
    static func data(isVod: Bool, supportsShaders: Bool, globalMode: PictureEffectMode,
                     selected: PictureEffectAnimeChain?) -> VodAnime4KRowData {
        let enabled = isVod && supportsShaders
        let compatible = globalMode != .off && globalMode != .custom
        let note: String
        if !isVod { note = FL("播放影视时可用。") }
        else if supportsShaders && !compatible { note = FL("全局画面效果为“关闭”或“自定义”时，不能单独选择。") }
        else { note = FL("只对正在播放的这部影视生效，不改变全局设置。") }
        // A blocked picture mode prevents picking a chain, not clearing the temporary selection.
        let current = isVod ? selected : nil
        return .init(enabled: enabled, title: current?.title ?? FL("跟随全局"), chainsEnabled: enabled && compatible,
                     selected: current, note: note)
    }
}

struct VodAnime4KRowActions {
    var select: (PictureEffectAnimeChain?) -> Void = { _ in }
}

struct VodAnime4KRowBody: View {
    let data: VodAnime4KRowData
    var actions = VodAnime4KRowActions()

    var body: some View {
        InspectorMenuRow(label: FL("本部影视的 Anime4K"), title: data.title) {
            option(nil)
            Divider()
            ForEach(PictureEffectAnimeChain.allCases, id: \.self) { chain in
                option(chain).disabled(!data.chainsEnabled)
            }
        }
        .disabled(!data.enabled)
        .inspectorEntryProbe(.anime4K)
        InspectorStatusLine(text: data.note, prefixed: false)
    }

    private func option(_ chain: PictureEffectAnimeChain?) -> some View {
        let title = chain?.title ?? FL("跟随全局")
        return Button {
            guard data.enabled, chain == nil || data.chainsEnabled else { return }
            actions.select(chain)
        } label: {
            if data.selected == chain { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
        .accessibilityLabel(title)
    }
}

extension FlayerSession {
    private static let inspectorAnimeFixture = FlayerSessionSlotKey<VodAnime4KRowData>("player-inspector.anime4K")

    var snapshotVodAnime4K: VodAnime4KRowData? {
        get { slots.value(for: Self.inspectorAnimeFixture) }
        set { slots.set(newValue, for: Self.inspectorAnimeFixture) }
    }
}

struct VodAnime4KRowLive: View {
    let session: FlayerSession

    var body: some View {
        let preferences = (session.attachedPreferences ?? .shared).value
        if PlayerInspectorGates(preferences).anime4K {
            if let fixture = session.snapshotVodAnime4K {
                VodAnime4KRowBody(data: fixture)
            } else {
                let _ = session.ui.vodPlayback.revision
                let generation = session.controller.generation
                let source = session.model.media?.sourceURL
                let isVod = VodLineMenuRules.isVodPlayback(url: source)
                let data = VodAnime4KRules.data(isVod: isVod, supportsShaders: session.model.capabilities.supportsShaders,
                                               globalMode: preferences.pictureEffects.mode,
                                               selected: isVod ? session.vodPlayback.selectedAnime4K : nil)
                VodAnime4KRowBody(data: data, actions: .init(select: { chain in
                    guard generation == session.controller.generation, source == session.model.media?.sourceURL,
                          source == session.controller.originalSource?.url,
                          PlayerInspectorGates(session: session).anime4K else { return }
                    session.selectVodAnime4K(chain)
                }))
            }
        }
    }
}
