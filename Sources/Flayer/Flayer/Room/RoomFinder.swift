import SwiftUI

// The pieces of search, the command palette and quick search: a field where the top row has its own, lines of words under it, a hint at
// the foot. They stand in a `RoomListScreen`.

/// The search field while it is typed into. It has the place, the size and the glass of the top row's button (`RoomSearchButton`), so
/// that opening the search looks like the button turning into a field. The one cross empties the field, and closes an empty one.
struct RoomSearchBox<Input: View, Extras: View>: View {
    let frame: RoomLayout.Frame
    let symbol: String
    let isEmpty: Bool
    let clear: () -> Void
    let close: () -> Void
    let input: Input
    let extras: Extras

    init(frame: RoomLayout.Frame, symbol: String = "magnifyingglass", isEmpty: Bool, clear: @escaping () -> Void, close: @escaping () -> Void,
         @ViewBuilder input: () -> Input, @ViewBuilder extras: () -> Extras) {
        self.frame = frame
        self.symbol = symbol
        self.isEmpty = isEmpty
        self.clear = clear
        self.close = close
        self.input = input()
        self.extras = extras()
    }

    var body: some View {
        let place = frame.searchField
        HStack(spacing: FlayerSpace.control) {
            Image(systemName: symbol).font(.flayerGlyph(RoomMetrics.searchGlyph, weight: .medium)).foregroundStyle(FlayerPalette.textSecondary)
                .accessibilityHidden(true)
            input
                .textFieldStyle(.plain)
                .flayerFont(size: FlayerTextStyle.roomButton.baseSize)
                .foregroundStyle(FlayerPalette.textPrimary)
            extras
                .flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(1)
                .fixedSize()
            FlayerIconButton(symbol: "xmark", label: isEmpty ? FL("关闭", context: "close") : FL("清空搜索"), size: FlayerMetrics.inspectorHeaderButton,
                             action: isEmpty ? close : clear)
        }
        .padding(.leading, RoomMetrics.searchPadding)
        .padding(.trailing, FlayerSpace.control)
        .frame(width: place.width, height: RoomMetrics.topBarHeight)
        .contentShape(Capsule())
        .roomGlass(in: Capsule())
        .flayerLayoutProbe("finder.field")
        .padding(.leading, place.x - frame.lead)
    }
}

/// The lines under the field: they scroll, fade out at both ends, and begin a little left of the text so that the band of light can.
struct RoomFinderList<ID: Hashable, Content: View>: View {
    let selection: ID?
    let content: Content
    @StateObject private var height = FlayerLocal<CGFloat>(0)

    init(selection: ID?, @ViewBuilder content: () -> Content) {
        self.selection = selection
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            FlayerScrollView(.vertical, showsIndicators: false) {
                RoomBeamList(selection: selection) { content }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    // At rest the first line stands below the fade, not in it.
                    .padding(.top, RoomMetrics.finderFadeTop)
                    .roomClosesBelow(height.value, margin: RoomMetrics.finderFadeBottom)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height.value = $0 }
            .scrollBounceBehavior(.basedOnSize)
            .mask { fade }
            // Only a change moves the list: the first row is there from the start.
            .onChange(of: selection) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
        }
        .padding(.leading, -RoomMetrics.beamLead)
    }

    private var fade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.finderFadeTop)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.finderFadeBottom)
        }
    }
}

extension View {
    /// A list of a dialog, whose last line in view is cut by the list's end: it fades out there. Its content ends as much earlier.
    func roomListEnd() -> some View {
        mask {
            VStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: RoomMetrics.dialogListFade)
            }
        }
    }
}

/// The quiet heading of a group of lines.
struct RoomFinderHead: View {
    let title: String
    var isFirst = false

    var body: some View {
        Text(title).flayerFont(.roomCaption, emphasized: true).foregroundStyle(FlayerPalette.textTertiary)
            .lineLimit(1)
            .padding(.leading, RoomMetrics.beamLead)
            .padding(.bottom, FlayerSpace.gap)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.finderHead, alignment: .bottomLeading)
            .padding(.top, isFirst ? 0 : RoomMetrics.finderGroupGap)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One line: what it is, a fact, and a last word. The title gives way last, so that a long one is still read.
struct RoomFinderRow: View {
    let title: String
    var detail = ""
    var trailing = ""
    var symbol: String? = nil
    let action: () -> Void
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.roomFrame) private var frame

    static func titleWidth(_ frame: RoomLayout.Frame?, scale: CGFloat) -> CGFloat {
        (frame?.sidebarVisible == false ? RoomMetrics.finderTitleWidthNarrow : RoomMetrics.lineTitleWidth) * max(scale, 1)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: FlayerSpace.sm) {
                HStack(spacing: FlayerSpace.control) {
                    if let symbol { Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.rowSymbolSize, weight: .medium)).accessibilityHidden(true) }
                    Text(title).flayerFont(.roomLine).lineLimit(1).truncationMode(.tail)
                }
                .frame(minWidth: Self.titleWidth(frame, scale: textScale) - FlayerSpace.sm, alignment: .leading)
                .layoutPriority(1)
                if !detail.isEmpty {
                    Text(detail).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
                        .frame(minWidth: 0, idealWidth: RoomMetrics.finderDetailWidth * max(textScale, 1), alignment: .leading)
                }
                Spacer(minLength: 0)
                if !trailing.isEmpty {
                    Text(trailing).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).fixedSize()
                }
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.leading, RoomMetrics.beamLead)
            .padding(.trailing, FlayerSpace.md)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.lineHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .help(title)
        .accessibilityLabel([title, detail, trailing].filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

/// Text that stands where the first line would: nothing found, or nothing yet.
struct RoomFinderNote: View {
    let title: String
    var message: String? = nil
    var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.gap) {
            HStack(spacing: FlayerSpace.control) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(title).flayerFont(isBusy ? .roomMeta : .roomFolder).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2)
            }
            if let message { Text(message).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textSecondary) }
        }
        .padding(.leading, RoomMetrics.beamLead)
        .frame(maxWidth: .infinity, minHeight: RoomMetrics.lineHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The keys that work here, and what else can be opened from here.
struct RoomFinderFoot<Trailing: View>: View {
    let hint: String
    let trailing: Trailing

    init(hint: String, @ViewBuilder trailing: () -> Trailing) {
        self.hint = hint
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(hint).flayerFont(.roomNote).foregroundStyle(FlayerPalette.textTertiary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            trailing
        }
        .frame(height: RoomMetrics.finderFoot)
    }
}
