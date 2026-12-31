import SwiftUI

// MARK: - The notes that moved behind an info button

/// The texts of the settings notes that explain one control (or say where else it can be changed). Such a note is shown
/// behind an info button right after the control's label instead of under the row. The panes use these constants, and the
/// sidebar search indexes the same texts, so a pane is still found by the words of a note that moved.
/// Notes that stay visible (data that leaves the machine or how traffic is routed, deletions, results, warnings that say what stops
/// working, group notes) are not listed here.
enum SettingsHelpText {
    static var interfaceLanguage: String { FL("首次启动按系统语言选择（没有对应语言时使用英文）。在这里选择后会一直保持，重新打开 Flayer 后生效。也可以在系统设置 › 通用 › 语言与地区 › 应用程序中为 Flayer 单独设置。") }
    static var seamless: String { FL("预读会在当前文件快结束时提前打开下一个本地文件，切换更快；合并会把列表中的本地文件拼成一条时间线。") }
    static var qualityPresetScaling: String { FL("画质优先与均衡使用 Lanczos 缩放（缩小用 hermite）并启用 fruit 抖动；性能优先使用双线性缩放并关闭抖动。立即生效。") }
    static var qualityPresetCeiling: String { FL("画质预设同时是智能画面效果的上限：画质优先最多使用神经网络放大，这里的“均衡”最多使用轻量放大（画面效果模式“轻量”是另一个设置），性能优先不使用着色器。") }
    static var interpolation: String { FL("按显示器刷新率重采样，消除 24 fps 素材的抖动。音频直通时不可用。") }
    static var equalizerBands: String { FL("逐频段调整在播放器检查器的“音频”页。") }
    static var systemSpatialControlCenter: String { FL("Flayer 看不到系统此刻是否在做空间音频，请在控制中心的 AirPods 音量里查看。") }
    static var systemSpatialEngine: String { FL("交给 macOS 这一步目前只对“系统 AVFoundation”内核生效；Flayer 自己的耳机环绕在两种内核上都会关闭。") }
    static var overrideASS: String { FL("关闭时保留特效字幕的原始排版（推荐）；开启后统一使用上面的字体和颜色。") }
    static var liveQuality: String { FL("线路自动测速择优；播放中可在检查器的“直播”页切换画质和线路。") }
    static var webVideoQuality: String { LiveSettingsPane.webVideoQualityNote }
    static var interfaceTextSize: String { FL("影响控制栏、检查器、浮层、对话框、工具面板与设置；字幕、弹幕字号在各自设置里调整。") }
    static var keyboardNavigation: String { FL("开启后可用 Tab 在顶栏、控制台与检查器之间移动焦点，空格与方向键操作焦点控件，Esc 把按键还给播放器。") }

    /// The moved texts of one pane, for the sidebar search.
    static func texts(for pane: FlayerSettingsPane) -> [String] {
        switch pane {
        case .general: return [interfaceLanguage]
        case .playback: return [seamless]
        case .engine: return [qualityPresetScaling, qualityPresetCeiling]
        case .video: return [interpolation]
        case .audio: return [equalizerBands, systemSpatialControlCenter, systemSpatialEngine]
        case .subtitles: return [overrideASS]
        case .live: return [liveQuality, webVideoQuality]
                case .appearance: return [interfaceTextSize, keyboardNavigation]
        case .input: return BossKeyRules.helpTexts
        case .network, .translation, .library, .capture, .extensions, .advanced: return []
        }
    }
}

// MARK: - The info button

/// The text of the info button: the same text is the tooltip, the accessibility hint and the popover.
enum SettingsHelp {
    /// Several notes of one control read as paragraphs.
    static func combined(_ texts: [String]) -> String { texts.joined(separator: "\n\n") }
    static let buttonSize: CGFloat = 17
    static let popoverMaxWidth: CGFloat = 320
}

/// The small round "i" after a row's label. A click opens a popover with the unchanged note text.
struct SettingsHelpButton: View {
    let texts: [String]
    @StateObject private var open = FlayerLocal(false)
    private var isOpen: Bool { open.value }

    init(_ texts: [String]) { self.texts = texts }

    var tooltip: String { SettingsHelp.combined(texts) }
    var accessibilityHint: String { SettingsHelp.combined(texts) }

    var body: some View {
        Button { open.value.toggle() } label: {
            Image(systemName: isOpen ? "info.circle.fill" : "info.circle")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(isOpen ? AnyShapeStyle(FlayerPalette.mark) : AnyShapeStyle(FlayerPalette.textSecondary))
                .frame(width: SettingsHelp.buttonSize, height: SettingsHelp.buttonSize)
                .contentShape(Circle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
        .fixedSize()
        .preference(key: RoomFormLabelHasControl.self, value: true)
        // Sit on the label's baseline: the symbol's bottom edge is a little below its visual baseline.
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
        .help(tooltip)
        .accessibilityLabel(FL("说明"))
        .accessibilityHint(accessibilityHint)
        .popover(isPresented: $open.value, arrowEdge: .bottom) { SettingsHelpPopover(texts: texts) }
    }
}

/// The popover's content: the note text in the caption style, primary colour, at most 320 pt wide.
struct SettingsHelpPopover: View {
    let texts: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            ForEach(texts, id: \.self) { text in
                Text(text)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: SettingsHelp.popoverMaxWidth, alignment: .leading)
        .padding(FlayerSpace.md)
    }
}

/// A row label with the info button right after it: the label, then the "i", on one line of the row. The label may wrap;
/// the button stays after its last character and never takes a line of its own.
struct SettingsHelpLabel: View {
    let title: String
    let help: [String]
    /// For a row whose container already speaks the title; the help button stays reachable.
    var hidesSpokenTitle = false

    init(_ title: String, help: String..., hidesSpokenTitle: Bool = false) {
        self.title = title; self.help = help; self.hidesSpokenTitle = hidesSpokenTitle
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
            Text(title).roomFormTitle().accessibilityHidden(hidesSpokenTitle)
            SettingsHelpButton(help).layoutPriority(1)
        }
        .help(SettingsHelp.combined(help))
    }
}
