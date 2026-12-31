import AppKit
import SwiftUI

/// A film as a wide picture in a row: 16:9, how far it was watched, the title and what is left. The current one stands a little
/// larger and brighter than the rest.
struct RoomStillCard: View {
    let title: String
    var caption: String? = nil
    /// What VoiceOver says for the caption when the drawn one leaves something out (which episode it is); nil: the drawn caption.
    var spokenCaption: String? = nil
    var image: NSImage? = nil
    /// Watched fraction 0...1; nil or 0 draws no bar.
    var progress: Double? = nil
    var isCurrent = false
    /// nil: the width the window's layout gives a still.
    var width: CGFloat? = nil
    /// VoiceOver's two named actions; nil leaves one out.
    var play: (() -> Void)? = nil
    var openDetail: (() -> Void)? = nil
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var isHovering: Bool { hoverOverride ?? hovering.value }
    private var shownWidth: CGFloat { width ?? frame?.stillWidth ?? RoomMetrics.stillWidth }
    private var fraction: Double? { progress.flatMap { $0 > 0 ? min($0, 1) : nil } }

    static func scale(isCurrent: Bool, isHovering: Bool, reduceMotion: Bool) -> CGFloat {
        isCurrent ? RoomMetrics.currentScale : (isHovering && !reduceMotion ? RoomMetrics.hoverScale : 1)
    }

    var spokenValue: String { FlayerPosterTile.spokenValue(caption: spokenCaption ?? caption, progress: progress, isFinished: false) }

    var body: some View {
        let displayTitle = FlayerDisplayText.sanitized(title)
        Button(action: action) {
            VStack(alignment: .leading, spacing: RoomMetrics.stillCaptionGap) {
                picture
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    Text(displayTitle).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                    if let caption, !caption.isEmpty {
                        Text(FlayerDisplayText.sanitized(caption)).flayerFont(size: RoomMetrics.stillCaptionSize, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(FlayerPalette.textTertiary).lineLimit(1).layoutPriority(1)
                    }
                }
                .frame(width: shownWidth, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(RoomMetrics.stillRadius))).focusEffectDisabled()
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.picture, reduceMotion: reduceMotion), value: isCurrent)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isHovering)
        .help(displayTitle)
        .accessibilityLabel(displayTitle)
        .accessibilityValue(spokenValue)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityActions {
            if let play { Button(FL("播放"), action: play) }
            if let openDetail { Button(FL("查看详情"), action: openDetail) }
        }
    }

    private var picture: some View {
        let shape = RoundedRectangle(cornerRadius: RoomMetrics.stillRadius, style: .continuous)
        return Rectangle().fill(FlayerPalette.fillHover)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                } else {
                    Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary)
                }
            }
            .frame(width: shownWidth, height: (shownWidth * 9 / 16).rounded())
            .overlay(alignment: .bottom) { bar }
            .overlay {
                // A click on the current one plays it, and says so under the pointer.
                if isCurrent, isHovering {
                    Image(systemName: "play.fill").font(.flayerGlyph(RoomMetrics.stillPlayGlyph)).foregroundStyle(.white).flayerShadow(.roomStill)
                }
            }
            .clipShape(shape)
            .overlay { if increaseContrast { shape.strokeBorder(RoomPalette.pictureOutline, lineWidth: FlayerMetrics.outlineWidth) } }
            .brightness(isCurrent || isHovering ? 0 : RoomMetrics.otherStillBrightness)
            .flayerShadow(isCurrent ? .roomStillCurrent : .roomStill)
            .scaleEffect(Self.scale(isCurrent: isCurrent, isHovering: isHovering, reduceMotion: reduceMotion))
            .allowsHitTesting(false)
    }

    @ViewBuilder private var bar: some View {
        if let fraction {
            RoomProgressLine(fraction: fraction, width: shownWidth - 2 * RoomMetrics.stillBarInset, track: RoomPalette.trackOnPicture)
                .padding(.bottom, RoomMetrics.stillBarInset)
        }
    }
}

/// How far something was watched: a line three points high.
struct RoomProgressLine: View {
    let fraction: Double
    let width: CGFloat
    var track: Color? = nil

    var body: some View {
        let done = min(max(fraction, 0), 1)
        ZStack(alignment: .leading) {
            Capsule().fill(track.map { AnyShapeStyle($0) } ?? AnyShapeStyle(FlayerPalette.trackBackground))
            Capsule().fill(FlayerPalette.played).frame(width: done > 0 ? max(width * done, RoomMetrics.progressHeight) : 0)
        }
        .frame(width: max(width, 0), height: RoomMetrics.progressHeight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Where a shelf lies in its window. Not published: only the events of the mouse ask.
@MainActor
final class RoomShelfPlace: ObservableObject {
    var frame = CGRect.zero

    func isPressed(by event: NSEvent?) -> Bool {
        guard let event, [.leftMouseDown, .leftMouseUp].contains(event.type), let content = event.window?.contentView else { return false }
        return frame.contains(CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y))
    }
}

/// A titled row of pictures that runs sideways out of the window. It stands in a page's text column and reaches past both of its
/// edges: on the left the pictures fade out before the sidebar, on the right they go on to the window's edge.
struct RoomShelf<Item: Identifiable, Card: View>: View {
    let title: String
    var count: String? = nil
    /// Opens everything the shelf is a part of; the whole title is then the button.
    var more: (() -> Void)? = nil
    let items: [Item]
    let itemWidth: CGFloat
    /// Width over height of a tile's picture: the page buttons stand at its middle.
    var pictureAspect: CGFloat = 16.0 / 9.0
    /// What Return does on a picture. With it every picture is a stop of the keyboard and the left and right arrows go along the row.
    var open: ((Item) -> Void)? = nil
    /// For tiles that take the keyboard themselves (they answer more keys than Return): the one that has it, which is brought into view.
    var revealing: Item.ID? = nil
    /// The height of the tiles, for a row that may be long: only those in sight are then built. Nil builds all of them.
    var lazyRowHeight: CGFloat? = nil
    @ViewBuilder let tile: (Item) -> Card

    @FocusState private var focused: Item.ID?
    @StateObject private var geometry = FlayerLocal(FlayerShelfGeometry())
    @StateObject private var place = RoomShelfPlace()
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    init(title: String, count: String? = nil, more: (() -> Void)? = nil, items: [Item], itemWidth: CGFloat, pictureAspect: CGFloat = 16.0 / 9.0,
         open: ((Item) -> Void)? = nil, revealing: Item.ID? = nil, lazyRowHeight: CGFloat? = nil, @ViewBuilder tile: @escaping (Item) -> Card) {
        self.title = title
        self.count = count
        self.more = more
        self.items = items
        self.itemWidth = itemWidth
        self.pictureAspect = pictureAspect
        self.open = open
        self.revealing = revealing
        self.lazyRowHeight = lazyRowHeight
        self.tile = tile
    }

    private var lead: CGFloat { frame?.leadInContent ?? 0 }
    private var margin: CGFloat { frame?.margin ?? 0 }
    private var gap: CGFloat { frame?.pictureGap ?? RoomMetrics.pictureGap }
    /// Room above and below the row for a lifted picture and its shadow.
    private static var bleed: CGFloat { RoomMetrics.shelfBleed }
    private var overflows: Bool { FlayerShelfRules.overflows(count: items.count, itemWidth: itemWidth, spacing: gap, available: geometry.value.available) }
    private var engaged: Bool { (hoverOverride ?? hovering.value) || (focused ?? revealing) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: RoomMetrics.shelfHeadGap) {
            FlayerSectionHeader(title: title, count: count, titleStyle: .roomShelf, more: more)
                .flayerLayoutProbe("room.shelf.title." + title)
                .zIndex(1)
            ScrollViewReader { proxy in
                FlayerScrollView(.horizontal, showsIndicators: false) {
                    row.padding(.vertical, Self.bleed)
                }
                .contentMargins(.leading, lead, for: .scrollContent)
                .contentMargins(.trailing, margin, for: .scrollContent)
                .onScrollGeometryChange(for: FlayerShelfGeometry.self, of: {
                    FlayerShelfGeometry(offset: $0.contentOffset.x + $0.contentInsets.leading, content: $0.contentSize.width,
                                        available: max(0, $0.containerSize.width - $0.contentInsets.leading - $0.contentInsets.trailing))
                }, action: { _, new in if geometry.value != new { geometry.value = new } })
                .mask { fade }
                .contentShape(.interaction, FlayerShelfHitRegion(bleed: CGSize(width: 0, height: Self.bleed)))
                .padding(.vertical, -Self.bleed)
                .overlay(alignment: .top) { arrows(proxy) }
                // Measured before the paddings that put the row back into the text column, so that the fade at the left and the window's
                // margin at the right are a part of it.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { place.frame = $0 }
                .padding(.leading, -lead)
                .padding(.trailing, -margin)
                .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                    guard let next = RoomKeys.next(in: items.map(\.id), from: focused, step: press.key == .leftArrow ? -1 : 1), next != focused else { return .ignored }
                    focused = next
                    return .handled
                }
                // A lazy row can be built because one of its tiles was asked for: then there is no change to see.
                .onChange(of: focused ?? revealing, initial: lazyRowHeight != nil) { _, id in
                    // A picture that a click gave the keyboard is under the pointer already. Moving the row would put another one there
                    // before the second click of a double-click.
                    guard let id, !place.isPressed(by: NSApp.currentEvent) else { return }
                    withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: nil) }
                }
            }
            .onHover { hovering.value = $0 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .focusSection()
    }

    @ViewBuilder private var row: some View {
        let tiles = ForEach(items) { item in stop(item).frame(width: itemWidth).id(item.id) }
        if let lazyRowHeight {
            LazyHStack(alignment: .top, spacing: gap) { tiles }.frame(height: lazyRowHeight, alignment: .top)
        } else {
            HStack(alignment: .top, spacing: gap) { tiles }
        }
    }

    @ViewBuilder private func stop(_ item: Item) -> some View {
        if let open {
            tile(item)
                .focusable(false)
                .focusable()
                .focused($focused, equals: item.id)
                .focusEffectDisabled()
                .onKeyPress(keys: [.return, .space], phases: .down) { _ in open(item); return .handled }
                .overlay(alignment: .top) {
                    FlayerFocusRing(shape: .rounded(RoomMetrics.stillRadius), isFocused: focused == item.id)
                        .frame(width: itemWidth, height: itemWidth / pictureAspect)
                }
        } else {
            tile(item)
        }
    }

    /// Pictures that have scrolled past the text's left edge fade out before the sidebar; the right edge is the window's own.
    private var fade: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: max(lead - RoomMetrics.shelfFadeGap, 0))
            Rectangle()
        }
    }

    private func arrows(_ proxy: FlayerScrollProxy) -> some View {
        let atStart = geometry.value.offset <= 0.5, atEnd = geometry.value.offset + geometry.value.available >= geometry.value.content - 0.5
        let shown = FlayerShelfRules.arrows(overflows: overflows, atStart: atStart, atEnd: atEnd, engaged: engaged)
        return HStack {
            if shown.back { arrow("chevron.left", label: FL("向前滚动"), step: -1, proxy) }
            Spacer(minLength: 0)
            if shown.forward { arrow("chevron.right", label: FL("向后滚动"), step: 1, proxy) }
        }
        .padding(.horizontal, FlayerSpace.md)
        .padding(.top, max((itemWidth / pictureAspect - FlayerMetrics.iconButton) / 2, 0))
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
    }

    private func arrow(_ symbol: String, label: String, step: Int, _ proxy: FlayerScrollProxy) -> some View {
        FlayerIconButton(symbol: symbol, label: label) {
            let page = FlayerShelfRules.pageStep(visibleCount: FlayerShelfRules.visibleCount(itemWidth: itemWidth, spacing: gap, available: geometry.value.available))
            let first = FlayerShelfRules.firstVisible(offset: geometry.value.offset, itemWidth: itemWidth, spacing: gap)
            let index = FlayerShelfRules.target(firstVisible: first, delta: page * step, count: items.count)
            guard items.indices.contains(index) else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(items[index].id, anchor: .leading) }
        }
        .transition(.opacity)
        .accessibilityHidden(true)
        .focusable(false)
    }
}
