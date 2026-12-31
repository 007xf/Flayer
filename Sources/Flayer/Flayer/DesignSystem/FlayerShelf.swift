import SwiftUI

/// The text button at the end of a shelf's title row (显示全部).
struct FlayerShelfTrailing {
    let title: String
    let action: () -> Void
}

/// What a shelf decides without a view: whether the row overflows, how far a page step goes, which arrows show. Pure.
enum FlayerShelfRules {
    /// A lifted picture grows on both sides; allow for its shadow before the scroll view clips the row.
    static func bleed(itemWidth: CGFloat) -> CGSize {
        let shadow = FlayerShadow.posterLifted
        let lift = posterLift(itemWidth: itemWidth)
        return CGSize(width: ceil(shadow.radius + lift.width),
                      height: ceil(shadow.radius + abs(shadow.y) + lift.height))
    }

    private static func posterLift(itemWidth: CGFloat) -> CGSize {
        let x = max(itemWidth, 0) * (FlayerMetrics.posterLiftScale - 1) / 2
        return CGSize(width: x, height: x / FlayerMetrics.posterAspect)
    }

    /// Fade the outside of the shadow room, but not the part a raised poster can occupy.
    static func shadowFade(itemWidth: CGFloat) -> CGSize {
        let room = bleed(itemWidth: itemWidth)
        let lift = posterLift(itemWidth: itemWidth)
        return CGSize(width: max(0, room.width - ceil(lift.width)),
                      height: max(0, room.height - ceil(lift.height)))
    }

    /// The tiles are wider than the room they have.
    static func overflows(count: Int, itemWidth: CGFloat, spacing: CGFloat, available: CGFloat) -> Bool {
        guard count > 0, available > 0 else { return false }
        return CGFloat(count) * (itemWidth + spacing) - spacing > available + 0.5
    }

    /// Whole tiles that fit in `available` (at least one).
    static func visibleCount(itemWidth: CGFloat, spacing: CGFloat, available: CGFloat) -> Int {
        max(Int((available + spacing) / max(itemWidth + spacing, 1)), 1)
    }

    /// One page step scrolls the visible tiles less one (so that the last tile seen stays in view), at least one.
    static func pageStep(visibleCount: Int) -> Int { max(visibleCount - 1, 1) }

    /// The index to scroll to after `delta` tiles from `firstVisible`, kept inside the row.
    static func target(firstVisible: Int, delta: Int, count: Int) -> Int { min(max(firstVisible + delta, 0), max(count - 1, 0)) }

    /// The index of the first tile that is at least half in view, for a scroll offset.
    static func firstVisible(offset: CGFloat, itemWidth: CGFloat, spacing: CGFloat) -> Int {
        max(Int((offset + (itemWidth + spacing) / 2) / max(itemWidth + spacing, 1)), 0)
    }

    struct Arrows: Equatable {
        var back: Bool
        var forward: Bool
    }

    /// The page arrows: only on a row that overflows, only while the pointer is over it or the keyboard focus is in it, the back arrow
    /// not at the start and the forward arrow not at the end.
    static func arrows(overflows: Bool, atStart: Bool, atEnd: Bool, engaged: Bool) -> Arrows {
        guard overflows, engaged else { return Arrows(back: false, forward: false) }
        return Arrows(back: !atStart, forward: !atEnd)
    }

    /// Which ends of an overflowing row fade into the page.
    static func fades(overflows: Bool, atStart: Bool, atEnd: Bool) -> Arrows {
        guard overflows else { return Arrows(back: false, forward: false) }
        return Arrows(back: !atStart, forward: !atEnd)
    }
}

/// The scroll view paints beyond the row; that paint is not another control.
struct FlayerShelfHitRegion: Shape {
    let bleed: CGSize

    func path(in rect: CGRect) -> Path {
        guard rect.width > 2 * bleed.width, rect.height > 2 * bleed.height else { return Path() }
        return Path(rect.insetBy(dx: bleed.width, dy: bleed.height))
    }
}

/// A titled row of tiles that scrolls sideways.
struct FlayerShelf<Item: Identifiable, Tile: View, Accessory: View>: View {
    let title: String
    let titleStyle: FlayerTextStyle
    var count: String?
    var trailing: FlayerShelfTrailing?
    let items: [Item]
    let itemWidth: CGFloat
    var spacing: CGFloat
    var focusedID: Item.ID?
    @ViewBuilder let tile: (Item) -> Tile
    private let accessory: Accessory

    @StateObject private var geometry = FlayerLocal(FlayerShelfGeometry())
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerFamily) private var family

    init(title: String, titleStyle: FlayerTextStyle = .sectionTitle, count: String? = nil, items: [Item], itemWidth: CGFloat, spacing: CGFloat = FlayerMetrics.homeTileGap,
         focusedID: Item.ID? = nil, @ViewBuilder tile: @escaping (Item) -> Tile, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.titleStyle = titleStyle
        self.count = count
        self.trailing = nil
        self.items = items
        self.itemWidth = itemWidth
        self.spacing = spacing
        self.focusedID = focusedID
        self.tile = tile
        self.accessory = accessory()
    }

    private var bleed: CGSize { FlayerShelfRules.bleed(itemWidth: itemWidth) }
    private var overflows: Bool { FlayerShelfRules.overflows(count: items.count, itemWidth: itemWidth, spacing: spacing, available: geometry.value.available) }
    private var visibleCount: Int { FlayerShelfRules.visibleCount(itemWidth: itemWidth, spacing: spacing, available: geometry.value.available) }
    private var firstVisible: Int { FlayerShelfRules.firstVisible(offset: geometry.value.offset, itemWidth: itemWidth, spacing: spacing) }
    private var atStart: Bool { geometry.value.offset <= 0.5 }
    private var atEnd: Bool { geometry.value.offset + geometry.value.available >= geometry.value.content - 0.5 }
    private var engaged: Bool { (hoverOverride ?? hovering.value) || focusedID != nil }

    var body: some View {
        let bleed = self.bleed
        VStack(alignment: .leading, spacing: FlayerMetrics.sectionHeaderGap) {
            HStack(alignment: .firstTextBaseline) {
                // In the room the title itself opens everything; there is no second button at the end of the row.
                FlayerSectionHeader(title: title, count: count, titleStyle: titleStyle, more: family == .room ? trailing?.action : nil)
                if let trailing, family != .room {
                    FlayerPillButton(title: trailing.title, style: .ghost, size: .compact, action: trailing.action)
                        .environment(\.flayerGhostPillAlignsText, true)
                }
                accessory
            }
            .zIndex(1)
            ScrollViewReader { proxy in
                ZStack {
                    FlayerScrollView(.horizontal, showsIndicators: false) {
                        // Give each scroll target its own shadow margins so scrollTo(.leading) and keyboard reveal
                        // still place the picture at the original edge. Reclaim both margins between neighbours.
                        LazyHStack(alignment: .top, spacing: spacing - 2 * bleed.width) {
                            ForEach(items) { item in
                                tile(item).frame(width: itemWidth)
                                    .padding(.horizontal, bleed.width)
                                    .id(item.id)
                            }
                        }
                        .padding(.vertical, bleed.height)
                    }
                    .onScrollGeometryChange(for: FlayerShelfGeometry.self, of: {
                        FlayerShelfGeometry(offset: $0.contentOffset.x, content: max(0, $0.contentSize.width - 2 * bleed.width),
                                            available: max(0, $0.containerSize.width - 2 * bleed.width))
                    }, action: { _, new in if geometry.value != new { geometry.value = new } })
                    .mask(fade)
                    .contentShape(.interaction, FlayerShelfHitRegion(bleed: bleed))
                    .padding(.horizontal, -bleed.width)
                    .padding(.vertical, -bleed.height)
                    arrows(proxy: proxy)
                }
                .onChange(of: focusedID) { _, id in
                    guard let id else { return }
                    withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: nil) }
                }
            }
            .onHover { hovering.value = $0 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .focusSection()
    }

    /// A shadow has four soft edges. Where more tiles remain, keep the original 60 pt fade inside the viewport.
    private var fade: some View {
        let fades = FlayerShelfRules.fades(overflows: overflows, atStart: atStart, atEnd: atEnd)
        let outer = FlayerShelfRules.shadowFade(itemWidth: itemWidth)
        return HStack(spacing: 0) {
            if fades.back {
                Color.clear.frame(width: bleed.width)
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: FlayerMetrics.detailCastFade)
            } else {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: outer.width)
            }
            Rectangle().fill(Color.black)
            if fades.forward {
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: FlayerMetrics.detailCastFade)
                Color.clear.frame(width: bleed.width)
            } else {
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: outer.width)
            }
        }
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: outer.height)
                Rectangle().fill(Color.black)
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: outer.height)
            }
        }
    }

    @ViewBuilder private func arrows(proxy: FlayerScrollProxy) -> some View {
        let shown = FlayerShelfRules.arrows(overflows: overflows, atStart: atStart, atEnd: atEnd, engaged: engaged)
        let centre = itemWidth / FlayerMetrics.posterAspect / 2 - FlayerMetrics.iconButton / 2
        HStack {
            if shown.back { arrow("chevron.left", label: FL("向前滚动"), delta: -1, proxy: proxy) }
            Spacer(minLength: 0)
            if shown.forward { arrow("chevron.right", label: FL("向后滚动"), delta: 1, proxy: proxy) }
        }
        .padding(.top, max(centre, 0))
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: shown)
    }

    private func arrow(_ symbol: String, label: String, delta: Int, proxy: FlayerScrollProxy) -> some View {
        FlayerIconButton(symbol: symbol, label: label, size: FlayerMetrics.iconButton) {
            let step = FlayerShelfRules.pageStep(visibleCount: visibleCount) * delta
            let index = FlayerShelfRules.target(firstVisible: firstVisible, delta: step, count: items.count)
            guard items.indices.contains(index) else { return }
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { proxy.scrollTo(items[index].id, anchor: .leading) }
        }
        .background {
            if family != .room {
                Circle().fill(FlayerPalette.Surface.background).overlay(Circle().fill(increaseContrast ? FlayerPalette.selectedFill : FlayerPalette.quietFill))
            }
        }
        .transition(.opacity)
        .accessibilityHidden(true)
        .focusable(false)
    }
}

/// What the shelf reads of its scroll view.
struct FlayerShelfGeometry: Equatable {
    var offset: CGFloat = 0
    var content: CGFloat = 0
    var available: CGFloat = 0
}

extension FlayerShelf where Accessory == EmptyView {
    init(title: String, titleStyle: FlayerTextStyle = .sectionTitle, count: String? = nil, trailing: FlayerShelfTrailing? = nil, items: [Item], itemWidth: CGFloat,
         spacing: CGFloat = FlayerMetrics.homeTileGap, focusedID: Item.ID? = nil, @ViewBuilder tile: @escaping (Item) -> Tile) {
        self.init(title: title, titleStyle: titleStyle, count: count, items: items, itemWidth: itemWidth, spacing: spacing, focusedID: focusedID,
                  tile: tile, accessory: { EmptyView() })
        self.trailing = trailing
    }
}
