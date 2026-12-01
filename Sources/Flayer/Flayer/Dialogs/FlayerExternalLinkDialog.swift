import AppKit
import SwiftUI

/// The question a flayer:// link or an address from the Services menu asks before anything is opened: where it came from, what
/// it points at in full, and three answers. The same in-window dialog as the other prompts.
struct FlayerExternalLinkDialog: View {
    typealias Decision = FlayerExternalOpenService.Decision

    let request: FlayerExternalOpenService.PendingRequest
    let finish: (Decision) -> Void

    /// One button of the dialog.
    struct Choice: Equatable {
        enum Style: Equatable { case prominent, secondary }
        let decision: Decision
        let title: String
        let style: Style
        /// Return activates it.
        let isDefault: Bool
        /// Escape activates it.
        let isCancel: Bool
    }

    /// The buttons in reading order, the default one at the trailing end. 打开并记住此来源 only exists for an address with a host
    /// (a local file has no source to remember).
    static func choices(for request: FlayerExternalOpenService.PendingRequest) -> [Choice] {
        var result = [Choice(decision: .cancel, title: FlayerExternalOpenService.Labels.cancel, style: .secondary, isDefault: false, isCancel: true)]
        if request.rememberableHost != nil {
            result.append(Choice(decision: .openAndRememberSource, title: FlayerExternalOpenService.Labels.openAndRemember, style: .secondary,
                                 isDefault: false, isCancel: false))
        }
        result.append(Choice(decision: .openOnce, title: FlayerExternalOpenService.Labels.openOnce, style: .prominent, isDefault: true, isCancel: false))
        return result
    }

    /// The text of the target row: the whole address, or the path of a local file.
    static func targetText(for request: FlayerExternalOpenService.PendingRequest) -> String {
        request.displayPath ?? request.target.absoluteString
    }

    /// The line that says what remembering does, with the host it applies to.
    static func rememberNote(host: String) -> String { FL("记住后，指向 \(host) 的链接不再询问。") }

    /// What the link came from outside: macOS gives no sender, so the dialog says so.
    static var originNote: String { FL("此链接来自 Flayer 之外，macOS 不会告知它来自哪个应用。") }

    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            header
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) {
                FlayerFormLabelRow(label: FL("来源"), labelAtTop: true) {
                    Text(request.sourceLabel)
                        .flayerFont(.surfaceBody)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                FlayerFormLabelRow(label: FL("目标"), labelAtTop: true) {
                    FlayerLinkTargetText(text: Self.targetText(for: request))
                }
            }
            if let host = request.rememberableHost {
                FlayerDialogMessage(text: Self.rememberNote(host: host))
            }
            buttons
        }
        .padding(FlayerSpace.xl)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: FlayerSpace.md) {
            Image(systemName: request.scheme == "file" ? "doc" : "link")
                .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold))
                .foregroundStyle(FlayerPalette.accent)
                .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                FlayerShortText(text: FlayerExternalOpenService.Labels.title, style: .sectionTitle)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                FlayerDialogMessage(text: Self.originNote)
            }
            Spacer(minLength: 0)
        }
    }

    /// One row when the buttons fit, otherwise one under the other with the default on top (a narrow window or a long translation).
    private var buttons: some View {
        let choices = Self.choices(for: request)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                Spacer(minLength: 0)
                ForEach(choices, id: \.decision) { button($0) }
            }
            VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                ForEach(choices.reversed(), id: \.decision) { button($0) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func button(_ choice: Choice) -> some View {
        FlayerPillButton(title: choice.title, style: choice.style == .prominent ? .prominent : .secondary,
                         isDefault: choice.isDefault, isCancel: choice.isCancel) { finish(choice.decision) }
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// The address a link points at: the whole text, cut in the middle only when it does not fit in two lines, in the secondary colour like the
/// other paths. The whole address is the tooltip and the Copy item; the text can be selected when nothing is
/// cut (selecting a shortened text would copy the ellipsis).
struct FlayerLinkTargetText: View {
    static let maxLines = 2
    let text: String
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var width = FlayerLocal<CGFloat>(0)

    private var shown: String {
        guard width.value > 0 else { return text }
        return FlayerFit.middleTruncated(text, font: FlayerFit.nsFont(.surfaceBody, scale: textScale), width: width.value, maxLines: Self.maxLines)
    }

    var body: some View {
        let displayed = shown
        Group {
            if displayed == text {
                label(displayed).textSelection(.enabled)
            } else {
                label(displayed)
            }
        }
        .contextMenu { Button(FL("拷贝")) { Self.copy(text) } }
        .help(text)
        .accessibilityValue(text)
    }

    private func label(_ value: String) -> some View {
        Text(value)
            .flayerFont(.surfaceBody)
            .foregroundStyle(FlayerPalette.textSecondary)
            .lineLimit(Self.maxLines)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { proxy in Color.clear.preference(key: FlayerLinkTargetWidthKey.self, value: proxy.size.width) })
            .onPreferenceChange(FlayerLinkTargetWidthKey.self) { value in if width.value != value { width.value = value } }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct FlayerLinkTargetWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
