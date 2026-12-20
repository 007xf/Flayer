import SwiftUI

/// What the 设置 › 账号 YouTube / Google option shows for the browser sign-in: one status line (a symbol and its text, so the state
/// never rests on colour alone), the line under it, and whether the 检测 button can act. It is a pure map from the back end's
/// `YouTubeBrowserAccountModel.State`; all wording that the back end owns is taken from it unchanged.
struct YouTubeSignInStatus: Equatable {
    enum Tone: Equatable { case neutral, success, warning }

    let symbol: String
    let text: String
    let tone: Tone
    /// A spinner stands in for the symbol while a check runs.
    let showsProgress: Bool
    /// The sentence under the line: what to do, which browser is meant, or when the check ran.
    let note: String?
    let checkEnabled: Bool

    static func make(state: YouTubeBrowserAccountModel.State, canCheck: Bool, browser: YtDlpBrowser?,
                     timeText: (Date) -> String = YouTubeSignInStatus.defaultTimeText) -> YouTubeSignInStatus {
        var text = state.statusText
        switch state {
        case .optInRequired:
            // Off reads as off: the back end's own word, 未登录, is what a checked browser without a sign-in says.
            return .init(symbol: "minus.circle", text: FL("未开启"), tone: .neutral, showsProgress: false, note: state.detailText, checkEnabled: canCheck)
        case .browserUnavailable:
            // The picker's own note under it already says what to do, so the line carries none.
            return .init(symbol: "exclamationmark.triangle", text: FL("未选择浏览器"), tone: .warning, showsProgress: false, note: nil, checkEnabled: canCheck)
        case .notChecked:
            let note = browser.map {
                FlayerAppNameSpacing.format(FL("将检测 \(verbatim: $0.displayName) 中的 Google 登录。"), appName: $0.displayName)
            }
            return .init(symbol: "questionmark.circle", text: text, tone: .neutral, showsProgress: false, note: note, checkEnabled: canCheck)
        case .checking:
            return .init(symbol: "arrow.triangle.2.circlepath", text: text, tone: .neutral, showsProgress: true, note: nil, checkEnabled: canCheck)
        case .checked(let result):
            switch result.outcome {
            case .signedIn:
                return .init(symbol: "checkmark.circle.fill", text: text, tone: .success, showsProgress: false,
                             note: FL("检测于 \(verbatim: timeText(result.checkedAt))"), checkEnabled: canCheck)
            case .signedOut:
                return .init(symbol: "person.crop.circle.badge.xmark", text: text, tone: .neutral, showsProgress: false, note: state.detailText, checkEnabled: canCheck)
            case .cookieStoreUnreadable:
                return .init(symbol: "exclamationmark.triangle.fill", text: text, tone: .warning, showsProgress: false, note: state.detailText, checkEnabled: canCheck)
            case .resolverUnavailable:
                text = FL("解析器不可用")
                return .init(symbol: "wrench.and.screwdriver", text: text, tone: .warning, showsProgress: false, note: state.detailText, checkEnabled: canCheck)
            case .networkFailure, .timedOut, .inconclusive:
                return .init(symbol: "exclamationmark.circle", text: text, tone: .warning, showsProgress: false, note: state.detailText, checkEnabled: canCheck)
            }
        }
    }

    static func defaultTimeText(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute().locale(FlayerL10n.locale))
    }

    var color: AnyShapeStyle {
        switch tone {
        case .neutral: AnyShapeStyle(FlayerPalette.textSecondary)
        case .success: AnyShapeStyle(FlayerPalette.success)
        case .warning: AnyShapeStyle(FlayerPalette.warning)
        }
    }
}

/// The status line of that option: symbol or spinner, then the text. One accessibility element reading the text.
struct YouTubeSignInStatusLine: View {
    let status: YouTubeSignInStatus

    var body: some View {
        HStack(spacing: FlayerSpace.xs) {
            if status.showsProgress {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
            }
            Text(status.text).foregroundStyle(status.tone == .success ? AnyShapeStyle(FlayerPalette.success) : AnyShapeStyle(FlayerPalette.textPrimary))
                .lineLimit(2).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

extension YouTubeBrowserAccountModel.State {
    /// A check found the browser's Google sign-in usable.
    var isBrowserSignedIn: Bool {
        if case .checked(let result) = self, result.outcome == .signedIn { return true }
        return false
    }
}
