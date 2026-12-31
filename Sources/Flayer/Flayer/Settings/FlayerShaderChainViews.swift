import SwiftUI

/// Catalog commands that open the shader-stack editor (视频 › 像素着色器).
enum ShaderChainCommands {
    static let editPre = FlayerCommandID(rawValue: "flayer.menu.101_0_11_2_1_3")
    static let editPost = FlayerCommandID(rawValue: "flayer.menu.101_0_11_2_4_3")
    static let openFolder = FlayerCommandID(rawValue: "flayer.menu.101_0_11_2_7")
}

/// Current stacks as the video command service persists them.
struct ShaderChainSummary: View {
    let video: FlayerVideoCommandService

    var body: some View {
        let _ = video.changes.count
        let p = video.preferences
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            line(FL("缩放前"), p.preShaders, enabled: p.preShadersEnabled)
            line(FL("缩放后"), p.postShaders, enabled: p.postShadersEnabled)
            ForEach(video.shaderFailures, id: \.id) { failure in
                Text(FL("已跳过 \(MPVShaderLibrary.displayName(failure.id))：\(failure.reason)"))
                    .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).lineLimit(3)
            }
        }
    }

    private func line(_ title: String, _ ids: [String], enabled: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Text(title).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).frame(width: FlayerMetrics.settingsShaderLabelColumn, alignment: .leading)
            Text(Self.describe(ids, enabled: enabled))
                .flayerFont(.cardCaption).foregroundStyle(ids.isEmpty || !enabled ? FlayerPalette.textTertiary : FlayerPalette.textPrimary)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    static func describe(_ ids: [String], enabled: Bool) -> String {
        guard !ids.isEmpty else { return FL("无") }
        let names = ids.map(MPVShaderLibrary.displayName).joined(separator: " → ")
        return enabled ? names : FL("已停用：") + names
    }
}

/// 设置 › 解码与内核 › GPU 着色器. The preset picker reflects the persisted pre-resize
/// stack and applies a choice immediately; either stack opens in the chain editor.
struct ShaderChainSettingsSection: View {
    let session: FlayerSession
    @Bindable var store: FlayerPreferencesStore

    var body: some View {
        Section {
            if let video = session.controller.commandRuntime?.videoService {
                let _ = video.changes.count
                let current = Self.presetTag(for: video.preferences.preShaders)
                SettingsPickerRow(title: FL("缩放前预设"), selection: Binding(get: { current }, set: { tag in
                    guard tag != Self.customTag else { return }
                    let preset = MPVShaderLibrary.presets.first { $0.id == tag && !$0.shaderIDs.isEmpty }
                    store.value.shaderPresetID = preset?.id
                    Task { @MainActor in try? await video.setPreResizePreset(preset) }
                }), items: [("", FL("无"))] + MPVShaderLibrary.presets.filter { !$0.shaderIDs.isEmpty }.map { ($0.id, $0.name) }
                                  + (current == Self.customTag ? [(Self.customTag, FL("自定义"))] : []))
                let editable = session.controller.state(of: ShaderChainCommands.editPre)
                FlayerSettingsActionRow(title: FL("缩放前"),
                                        value: ShaderChainSummary.describe(video.preferences.preShaders, enabled: video.preferences.preShadersEnabled)) {
                    SettingsButton(FL("编辑…")) { edit(ShaderChainCommands.editPre) }.disabled(!editable.isEnabled)
                }
                FlayerSettingsActionRow(title: FL("缩放后"),
                                        value: ShaderChainSummary.describe(video.preferences.postShaders, enabled: video.preferences.postShadersEnabled)) {
                    SettingsButton(FL("编辑…")) { edit(ShaderChainCommands.editPost) }.disabled(!editable.isEnabled)
                }
                if !editable.isEnabled, let reason = editable.disabledReason {
                    SettingsNote(text: FL("现在不能编辑：\(reason)。打开视频后再试。"))
                }
                FlayerSettingsActionRow(title: FL("我的着色器")) {
                    SettingsButton(FL("打开着色器文件夹")) { session.perform(ShaderChainCommands.openFolder) }
                }
            }
        } header: {
            Text(FL("GPU 着色器"))
        } footer: {
            SettingsSectionFooter(id: "engine.shaders") { SettingsNote(text: FL("仅 mpv 内核可用。两条链依次交给 mpv；放进着色器文件夹的 mpv GLSL 文件（.glsl）会出现在“我的着色器”中。")) }
        }
    }

    /// The editor is a sheet on the player window, which sits behind Settings: bring it forward first.
    private func edit(_ command: FlayerCommandID) {
        session.window?.makeKeyAndOrderFront(nil)
        session.perform(command)
    }

    static let customTag = "flayer.shaders.custom"

    static func presetTag(for ids: [String]) -> String {
        guard !ids.isEmpty else { return "" }
        return MPVShaderLibrary.presets.first { $0.shaderIDs == ids }?.id ?? customTag
    }
}
