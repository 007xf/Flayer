import SwiftUI

/// What the actionable notice over the video shows: a symbol, a sentence and the one button.
struct FlayerActionNoticeData: Equatable {
    var symbol: String
    var text: String
    var actionTitle: String

    /// The newline separates the sentence from the selected line visually, but is not spoken.
    static func spokenText(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

struct FlayerActionNoticeActions {
    var perform: () -> Void = {}
    var dismiss: () -> Void = {}
    var hover: (Bool) -> Void = { _ in }
}

/// Where the notice stands and how wide it may be. The notice sits at the top left under the OSD; nothing here reads the session.
enum FlayerActionNoticeRules {
    /// Both the intrinsic and wrapping cards must start at the OSD's left edge, not at the centre of the width limit.
    static let leadingInset = FlayerSpace.chromeInset + FlayerSpace.xs
    static let cardAlignment: Alignment = .leading

    /// The top edge: where the OSD starts, and under the OSD when there is one.
    static func top(osdHeight: CGFloat?) -> CGFloat {
        FlayerMetrics.osdTopInset + (osdHeight.map { $0 + FlayerSpace.sm } ?? 0)
    }

    /// What the window leaves for the notice: the left inset, and the inspector's column when it is open.
    static func availableWidth(windowWidth: CGFloat, inspectorWidth: CGFloat?) -> CGFloat {
        windowWidth - leadingInset - FlayerSpace.chromeInset - (inspectorWidth.map { $0 + FlayerSpace.chromeInset } ?? 0)
    }

    /// The widest the notice gets: the HUD width, less what the window leaves, and never under the least width.
    static func maxWidth(windowWidth: CGFloat, inspectorWidth: CGFloat?) -> CGFloat {
        max(min(FlayerMetrics.hudWidth, availableWidth(windowWidth: windowWidth, inspectorWidth: inspectorWidth)), FlayerMetrics.actionNoticeMinWidth)
    }

    /// The window leaves at least the least width; below that the notice is not shown (⌘Z still undoes).
    static func hasRoom(windowWidth: CGFloat, inspectorWidth: CGFloat?) -> Bool {
        availableWidth(windowWidth: windowWidth, inspectorWidth: inspectorWidth) >= FlayerMetrics.actionNoticeMinWidth
    }

    /// The notice layer's own conditions (spec-player 1.8): there is a notice, media is present, the window is not the mini player and
    /// no overlay is up. The width and height conditions come on top of this (`hasRoom`, `fits`).
    static func isPresent(hasNotice: Bool, hasMedia: Bool, isMiniMode: Bool, overlay: FlayerOverlay) -> Bool {
        hasNotice && hasMedia && !isMiniMode && overlay == .none
    }

    /// With the chrome up, the notice must end above the transport bar.
    static func fits(top: CGFloat, height: CGFloat, transportMinY: CGFloat?, showChrome: Bool) -> Bool {
        guard showChrome, let transportMinY else { return true }
        return top + height <= transportMinY - FlayerSpace.sm
    }
}

/// Who set `ui.pointerInsideChrome` on behalf of a notice. The flag is shared with the rest of the chrome: a notice that goes away under
/// the pointer gets no hover exit, so it takes back what it set, and only that. A hover another part of the chrome holds stays.
final class FlayerNoticePointerHold {
    /// The notice whose hover set the flag; nil when the flag is not the notice's (not set, or set by another part of the chrome).
    private(set) var owner: UUID?
    /// The notice that currently holds the auto-dismiss pause via `ui.holdActionNotice(true)`, even when chrome already held `pointerInsideChrome`.
    private(set) var hoveredNotice: UUID?

    func hover(_ inside: Bool, notice: UUID, flag: inout Bool) {
        if inside {
            hoveredNotice = notice
            // A flag held by the chrome stays the chrome's; one left by the notice this one replaced passes to this one.
            if !flag || owner != nil { flag = true; owner = notice }
        } else {
            if hoveredNotice == notice { hoveredNotice = nil }
            if owner == notice {
                flag = false
                owner = nil
            }
        }
    }

    /// The notice is no longer on screen (dismissed, undone, expired, replaced, or hidden by the layer's conditions).
    /// Returns true if this notice had an active hover hold that must be released on `FlayerUIState`.
    @discardableResult
    func gone(notice: UUID, flag: inout Bool) -> Bool {
        if owner == notice {
            flag = false
            owner = nil
        }
        guard hoveredNotice == notice else { return false }
        hoveredNotice = nil
        return true
    }
}

/// The height of the OSD on screen, reported by the OSD layer (nil without an OSD) so that the notice sits under it.
struct FlayerOSDHeightKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

/// A notice for the picture renderer: what it says, and whether an OSD is shown over the video so that the notice sits under it.
struct FlayerActionNoticeFixture {
    var data: FlayerActionNoticeData
    var osdShown: Bool
}

/// The notice itself: a symbol, a sentence, one button and a close button, on the chrome glass. It reads only its data and calls only its actions.
struct FlayerActionNoticeBody: View {
    let data: FlayerActionNoticeData
    var maxWidth: CGFloat = FlayerMetrics.hudWidth
    var actions = FlayerActionNoticeActions()

    var body: some View {
        // The card is intrinsic when possible, otherwise the message wraps inside the unchanged width limit.
        ViewThatFits(in: .horizontal) {
            card.fixedSize(horizontal: true, vertical: false)
            card.frame(width: maxWidth, alignment: FlayerActionNoticeRules.cardAlignment)
        }
        .frame(maxWidth: maxWidth, alignment: FlayerActionNoticeRules.cardAlignment)
    }

    private var card: some View {
        HStack(spacing: FlayerSpace.sm) {
            Image(systemName: data.symbol)
                .font(.flayerGlyph(FlayerGlyph.sm + 1, weight: .semibold))
                .foregroundStyle(FlayerPalette.mark)
                .accessibilityHidden(true)
            message
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.textPrimary)
                .layoutPriority(1)
                .accessibilityHidden(true)
            actionButton
            FlayerIconButton(symbol: "xmark", label: FL("关闭提示"), size: FlayerMetrics.rowButton, action: actions.dismiss)
        }
        .padding(EdgeInsets(top: FlayerSpace.gap, leading: FlayerSpace.pill, bottom: FlayerSpace.gap, trailing: FlayerSpace.gap))
        .frame(minHeight: FlayerMetrics.osdMinHeight)
        .fixedSize(horizontal: false, vertical: true)
        .roomGlass(in: RoundedRectangle(cornerRadius: RoomMetrics.toastHeight / 2, style: .continuous), tint: RoomGlassTint.toast, interactive: false, neutral: true)
        .onHover { actions.hover($0) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FlayerActionNoticeData.spokenText(data.text))
    }

    @ViewBuilder private var message: some View {
        if let split = data.text.firstIndex(of: "\n") {
            // SwiftUI applies a Text's truncation to the whole paragraph. Give the line name its own
            // one-row budget, so the sentence cannot consume it or hide the identifying suffix.
            VStack(alignment: .leading, spacing: 0) {
                Text(String(data.text[..<split])).lineLimit(2)
                Text(String(data.text[data.text.index(after: split)...]))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else {
            Text(data.text).lineLimit(3)
        }
    }

    /// The button keeps its own width in every language: a long sentence wraps before the button is squeezed.
    private var actionButton: some View {
        FlayerPillButton(title: data.actionTitle, style: .secondary, size: .compact, action: actions.perform)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// The notice layer of the player: the one place that reads the session. It stands at the top left under the OSD, is absent over an
/// overlay, in the mini player, without media, in a window too narrow or too short for it, and while a window of the chrome would cover it.
struct FlayerActionNoticeLive: View {
    let session: FlayerSession
    /// The OSD on screen, if any (the notice stands under it).
    var osdHeight: CGFloat? = nil
    var showChrome = false
    var transportMinY: CGFloat? = nil
    @StateObject private var pointerHold = FlayerLocal(FlayerNoticePointerHold())
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

    private var ui: FlayerUIState { session.ui }

    var body: some View {
        let present = FlayerActionNoticeRules.isPresent(hasNotice: ui.actionNotice != nil, hasMedia: session.hasMedia, isMiniMode: ui.isMiniMode, overlay: ui.overlay)
        GeometryReader { proxy in
            let inspector = ui.inspectorVisible ? FlayerMetrics.inspectorWidth(scale: textScale) : nil
            let top = FlayerActionNoticeRules.top(osdHeight: osdHeight)
            VStack(alignment: .leading, spacing: 0) {
                if let item = ui.actionNotice,
                   present,
                   FlayerActionNoticeRules.hasRoom(windowWidth: proxy.size.width, inspectorWidth: inspector) {
                    FlayerMeasuredActionNotice(
                        top: top, transportMinY: transportMinY, showChrome: showChrome,
                        noticeID: item.id, onGone: {
                            if pointerHold.value.gone(notice: item.id, flag: &ui.pointerInsideChrome) {
                                ui.holdActionNotice(false)
                            }
                        },
                        notice: FlayerActionNoticeBody(
                            data: FlayerActionNoticeData(symbol: item.symbol, text: item.text, actionTitle: item.actionTitle),
                            maxWidth: FlayerActionNoticeRules.maxWidth(windowWidth: proxy.size.width, inspectorWidth: inspector),
                            actions: FlayerActionNoticeActions(
                                perform: { session.performActionNotice() },
                                dismiss: { ui.dismissActionNotice() },
                                hover: { inside in
                                    pointerHold.value.hover(inside, notice: item.id, flag: &ui.pointerInsideChrome)
                                    ui.holdActionNotice(inside)
                                })))
                        .transition(FlayerMotion.transition(.scale(0.96, anchor: .topLeading), reduceMotion: reduceMotion))
                        .id(item.id)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, top)
            .padding(.leading, FlayerActionNoticeRules.leadingInset)
            .focusSection()
        }
        .allowsHitTesting(present)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: ui.actionNotice?.id)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: osdHeight)
        .onChange(of: ui.isMiniMode || !session.hasMedia) { _, gone in
            if gone { ui.dismissActionNotice() }
        }
    }
}

/// Lay out the proposed card even when hidden. Measuring only the visible card would make it
/// impossible to recover when the window grows after the card was hidden.
private struct FlayerMeasuredActionNotice: View {
    let top: CGFloat
    let transportMinY: CGFloat?
    let showChrome: Bool
    let noticeID: UUID
    let onGone: () -> Void
    let notice: FlayerActionNoticeBody
    @StateObject private var height = FlayerLocal<CGFloat?>(nil)

    private var fits: Bool {
        guard showChrome, transportMinY != nil else { return true }
        guard let height = height.value else { return false }
        return FlayerActionNoticeRules.fits(top: top, height: height, transportMinY: transportMinY, showChrome: showChrome)
    }

    var body: some View {
        notice
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.value = $0 }
            .flayerLayoutProbe("player.notice")
            .opacity(fits ? 1 : 0)
            .allowsHitTesting(fits)
            .accessibilityHidden(!fits)
            .disabled(!fits)
            .background {
                if fits {
                    Color.clear.task(id: noticeID) {
                        AccessibilityNotification.Announcement(FlayerActionNoticeData.spokenText(notice.data.text)).post()
                    }
                }
            }
            .onChange(of: fits) { _, visible in
                if !visible { onGone() }
            }
            .onDisappear { onGone() }
    }
}
