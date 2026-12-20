import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("Shelf: overflow, paging, arrows and fade rules")
struct FlayerShelfTests {
    @Test func aRowOverflowsOnlyWhenItsTilesAreWiderThanTheRoom() {
        // 4 tiles of 100 with 10 between them take 430.
        #expect(!FlayerShelfRules.overflows(count: 4, itemWidth: 100, spacing: 10, available: 430))
        #expect(FlayerShelfRules.overflows(count: 4, itemWidth: 100, spacing: 10, available: 400))
        #expect(!FlayerShelfRules.overflows(count: 0, itemWidth: 100, spacing: 10, available: 0))
        #expect(!FlayerShelfRules.overflows(count: 1, itemWidth: 100, spacing: 10, available: 100))
    }

    @Test func aPageMovesByTheVisibleCountMinusOneAndNeverBelowOne() {
        #expect(FlayerShelfRules.pageStep(visibleCount: 6) == 5)
        #expect(FlayerShelfRules.pageStep(visibleCount: 2) == 1)
        #expect(FlayerShelfRules.pageStep(visibleCount: 1) == 1)
        #expect(FlayerShelfRules.pageStep(visibleCount: 0) == 1)
    }

    @Test func thePageTargetStopsAtBothEnds() {
        #expect(FlayerShelfRules.target(firstVisible: 0, delta: 5, count: 12) == 5)
        #expect(FlayerShelfRules.target(firstVisible: 8, delta: 5, count: 12) == 11)
        #expect(FlayerShelfRules.target(firstVisible: 2, delta: -5, count: 12) == 0)
    }

    @Test func theArrowsNeedAnOverflowingRowThePointerOrFocusAndAnEnd() {
        let none = FlayerShelfRules.arrows(overflows: false, atStart: true, atEnd: false, engaged: true)
        #expect(!none.back && !none.forward)
        let idle = FlayerShelfRules.arrows(overflows: true, atStart: true, atEnd: false, engaged: false)
        #expect(!idle.back && !idle.forward)
        let start = FlayerShelfRules.arrows(overflows: true, atStart: true, atEnd: false, engaged: true)
        #expect(!start.back && start.forward)
        let middle = FlayerShelfRules.arrows(overflows: true, atStart: false, atEnd: false, engaged: true)
        #expect(middle.back && middle.forward)
        let end = FlayerShelfRules.arrows(overflows: true, atStart: false, atEnd: true, engaged: true)
        #expect(end.back && !end.forward)
    }

    @Test func theFadeSitsOnlyAtAnEdgeThatHasMoreBehindIt() {
        let still = FlayerShelfRules.fades(overflows: false, atStart: true, atEnd: true)
        #expect(!still.back && !still.forward)
        let start = FlayerShelfRules.fades(overflows: true, atStart: true, atEnd: false)
        #expect(!start.back && start.forward)
        let end = FlayerShelfRules.fades(overflows: true, atStart: false, atEnd: true)
        #expect(end.back && !end.forward)
    }

    @Test func theFirstVisibleTileFollowsTheOffset() {
        #expect(FlayerShelfRules.firstVisible(offset: 0, itemWidth: 100, spacing: 10) == 0)
        #expect(FlayerShelfRules.firstVisible(offset: 221, itemWidth: 100, spacing: 10) == 2)
        #expect(FlayerShelfRules.firstVisible(offset: -30, itemWidth: 100, spacing: 10) == 0)
    }

    @MainActor @Test func shadowRoomDoesNotMoveTheTilesOrRowBelow() throws {
        struct Item: Identifiable { let id: Int }
        let items = (0..<3).map { Item(id: $0) }
        let width: CGFloat = 140, gap: CGFloat = 20
        let available = width * 3 + 2 * gap
        let bleed = FlayerShelfRules.bleed(itemWidth: width)
        let lift = width * (FlayerMetrics.posterLiftScale - 1) / 2
        #expect(bleed.width >= lift + FlayerShadow.posterLifted.radius)
        #expect(bleed.height >= lift / FlayerMetrics.posterAspect + FlayerShadow.posterLifted.radius + FlayerShadow.posterLifted.y)

        var reference: [Int: CGRect] = [:], actual: [Int: CGRect] = [:], inScroll: [Int: CGRect] = [:]
        let tile = Color.clear.frame(width: width, height: width / FlayerMetrics.posterAspect)
        let flat = VStack(alignment: .leading, spacing: FlayerMetrics.sectionHeaderGap) {
            HStack(alignment: .firstTextBaseline) { FlayerSectionHeader(title: "A", count: nil) }
            HStack(spacing: gap) {
                ForEach(items) { item in
                    tile.background {
                        GeometryReader { proxy in
                            let _ = reference[item.id] = proxy.frame(in: .named("flat"))
                            Color.clear
                        }
                    }
                }
            }
        }
        .coordinateSpace(.named("flat"))
        let shelf = FlayerShelf(title: "A", items: items, itemWidth: width, spacing: gap) { item in
            tile.background {
                GeometryReader { proxy in
                    let _ = actual[item.id] = proxy.frame(in: .named("shelf"))
                    let _ = inScroll[item.id] = proxy.frame(in: .scrollView(axis: .horizontal))
                    Color.clear
                }
            }
        }
        .coordinateSpace(.named("shelf"))
        let pair = VStack(spacing: 0) {
            flat.fixedSize(horizontal: false, vertical: true)
            shelf.fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: available).flayerTextScaleRoot().flayerHostedRoot()
        let host = NSHostingView(rootView: pair)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        for item in items {
            let expected = try #require(reference[item.id])
            let measured = try #require(actual[item.id])
            #expect(abs(measured.minX - expected.minX) <= 0.5 && abs(measured.minY - expected.minY) <= 0.5)
            #expect(measured.size == expected.size)
        }
        let first = try #require(inScroll[0])
        #expect(abs(first.minX - bleed.width) <= 0.5 && abs(first.minY - bleed.height) <= 0.5)
        let last = try #require(reference[2])
        #expect(abs(host.fittingSize.height - 2 * last.maxY) <= 1)
    }

    @MainActor @Test func theShelfKeepsItsFrozenInitializers() {
        struct Item: Identifiable { let id: Int }
        let plain = FlayerShelf(title: "x", count: nil, items: [Item(id: 1)], itemWidth: 100) { _ in EmptyView() }
        let trailing = FlayerShelf(title: "x", count: nil, trailing: FlayerShelfTrailing(title: "y") {}, items: [Item(id: 1)], itemWidth: 100) { _ in EmptyView() }
        // The calls above are the signature pin (they stop compiling when an initializer changes); hosting them shows both lay out.
        for shelf in [AnyView(plain), AnyView(trailing)] {
            let host = NSHostingView(rootView: shelf.frame(width: 600))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0 && host.fittingSize.width > 0)
        }
    }

    @MainActor @Test func shelfHeadingAndPrecedingTileOwnTheirPointerEvents() throws {
        let events = ShelfPointerLog()
        let stage = VStack(alignment: .leading, spacing: 0) {
            // The real compact “show all” pill in the shared header row, with a native pointer witness over its face.
            FlayerShelf(title: "最近添加", items: ShelfPointerItem.examples, itemWidth: Self.pointerTileWidth,
                        tile: { item in Self.pointerTile(item, row: "upper", events: events) }, accessory: {
                FlayerPillButton(title: "显示全部", style: .ghost, size: .compact, action: {})
                    .environment(\.flayerGhostPillAlignsText, true)
                    .overlay { ShelfPointerProbe(id: "showAll", events: events) }
            })
            // Zero gap deliberately puts this viewport's painted room close to the preceding caption.
            Self.pointerShelf("lower", events: events)
        }
        .padding(.horizontal, 32)
        .background { ShelfPointerProbe(id: "behindShelf", events: events) }
        try Self.withPointerWindow(stage) { window, host in
            let header = try #require(events.view("showAll", in: window))
            let upper = try #require(events.view("upper-0", in: window))
            let upperScroller = try #require(upper.enclosingScrollView)
            let lower = try #require(events.view("lower-0", in: window))
            let lowerScroller = try #require(lower.enclosingScrollView)
            #expect(upperScroller !== lowerScroller)
            let document = try #require(upperScroller.documentView)
            #expect(document.bounds.width > upperScroller.contentView.bounds.width, "Keep a real overflowing horizontal scroller.")
            let centre = NSPoint(x: header.bounds.midX, y: header.bounds.midY)
            #expect(upperScroller.bounds.contains(upperScroller.convert(centre, from: header)),
                    "The middle of show-all really overlaps its own scroll view's shadow room.")
            try Self.expectPointerEvents(in: window, host: host, at: centre, expected: header, log: events)

            // The FlayerPosterTile has both a picture and a caption. Witnesses cover its original whole cell.
            let imageBottom = upper.bounds.maxY - Self.pointerTileWidth / FlayerMetrics.posterAspect + 2
            try Self.expectPointerEvents(in: window, host: host, at: NSPoint(x: upper.bounds.midX, y: imageBottom), expected: upper, log: events)
            let caption = NSPoint(x: upper.bounds.midX, y: upper.bounds.minY + 1)
            try Self.expectPointerEvents(in: window, host: host, at: caption, expected: upper, log: events)
            let background = try #require(events.view("behindShelf", in: window))
            let paintOnly = NSPoint(x: upperScroller.bounds.minX + 2, y: upperScroller.bounds.midY)
            let belowShadow = background.convert(paintOnly, from: upperScroller)
            try Self.expectPointerEvents(in: window, host: host, at: belowShadow, expected: background, log: events)

            // This is still the horizontal scroll view, not a click-only replica. Its tile accepts points right
            // up to the edges, and the other row's first tile is separately hittable.
            for x in [upper.bounds.minX + 1, upper.bounds.maxX - 1] {
                try Self.expectPointerEvents(in: window, host: host, at: NSPoint(x: x, y: upper.bounds.midY), expected: upper, log: events)
            }
            try Self.expectPointerEvents(in: window, host: host, at: NSPoint(x: lower.bounds.midX, y: lower.bounds.midY), expected: lower, log: events)
        }
    }

    @MainActor @Test func shelfShadowRoomLeavesTheHeroButtonsReachable() throws {
        let events = ShelfPointerLog()
        let stage = VStack(alignment: .leading, spacing: 0) {
            // The same hero button row and button styles, at the edge of the hero to exercise the overlap.
            HomeHeroButtons {
                FlayerCapsuleButton(title: "继续播放", symbol: "play.fill", style: .onImagePrimary, action: {})
                    .overlay { ShelfPointerProbe(id: "resume", events: events) }
            } second: {
                FlayerCapsuleButton(title: "从头播放", style: .onImageSecondary, action: {})
                    .overlay { ShelfPointerProbe(id: "restart", events: events) }
            }
            .frame(height: 220, alignment: .bottomLeading)
            .background(FlayerPalette.OnVideo.solidPanel)
            Self.pointerShelf("belowHero", events: events)
        }
        try Self.withPointerWindow(stage) { window, host in
            let below = try #require(events.view("belowHero-0", in: window))
            _ = try #require(below.enclosingScrollView)
            for id in ["resume", "restart"] {
                let button = try #require(events.view(id, in: window))
                // Include the part closest to the shadow, not just the unobstructed centre.
                for y in [button.bounds.midY, button.bounds.minY + 2] {
                    try Self.expectPointerEvents(in: window, host: host, at: NSPoint(x: button.bounds.midX, y: y), expected: button, log: events)
                }
            }
        }
    }

    @Test func theShadowMaskFitsInsideBleedAndLeavesTheLiftedPosterOpaque() {
        for width in [CGFloat(80), 150, 280] {
            let bleed = FlayerShelfRules.bleed(itemWidth: width)
            let fade = FlayerShelfRules.shadowFade(itemWidth: width)
            let lift = width * (FlayerMetrics.posterLiftScale - 1) / 2
            #expect(fade.width > 0 && fade.height > 0)
            #expect(fade.width + lift <= bleed.width)
            #expect(fade.height + lift / FlayerMetrics.posterAspect <= bleed.height)
            // Use the full room apart from the rounded-up picture lift. All sides have room;
            // none need to resize the viewport or take space from the 60 pt continuation fade.
            #expect(bleed.width - fade.width - lift < 1)
            #expect(bleed.height - fade.height - lift / FlayerMetrics.posterAspect < 1)
            let rect = CGRect(x: 0, y: 0, width: 480 + 2 * bleed.width, height: 300 + 2 * bleed.height)
            let hit = FlayerShelfHitRegion(bleed: bleed).path(in: rect)
            #expect(hit.boundingRect == CGRect(origin: CGPoint(x: bleed.width, y: bleed.height), size: CGSize(width: 480, height: 300)))
            #expect(hit.contains(CGPoint(x: bleed.width + 1, y: bleed.height + 1)))
            #expect(!hit.contains(CGPoint(x: bleed.width - 1, y: rect.midY)))
            #expect(!hit.contains(CGPoint(x: rect.midX, y: bleed.height - 1)))
            #expect(!hit.contains(CGPoint(x: rect.maxX - bleed.width + 1, y: rect.midY)))
            #expect(!hit.contains(CGPoint(x: rect.midX, y: rect.maxY - bleed.height + 1)))
        }
    }

    @MainActor private static var pointerTileWidth: CGFloat { 150 }

    @MainActor private static func pointerTile(_ item: ShelfPointerItem, row: String, events: ShelfPointerLog) -> some View {
        FlayerPosterTile(title: "时轨之门", caption: "2024", action: {})
            .overlay { ShelfPointerProbe(id: "\(row)-\(item.id)", events: events) }
    }

    @MainActor private static func pointerShelf(_ row: String, events: ShelfPointerLog) -> some View {
        FlayerShelf(title: "继续观看", items: ShelfPointerItem.examples, itemWidth: pointerTileWidth) {
            pointerTile($0, row: row, events: events)
        }
    }

    @MainActor private static func withPointerWindow<V: View>(_ body: V,
        run: (NSWindow, NSHostingView<AnyView>) throws -> Void) throws {
        _ = NSApplication.shared
        let root = body.frame(width: 480, alignment: .leading).flayerTextScaleRoot().flayerHostedRoot()
        let host = NSHostingView(rootView: AnyView(root))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        try run(window, host)
    }

    /// Ask the hosted window's view hierarchy where a point goes, then exercise the returned native receiver.
    /// The witnesses keep this offscreen: no menu appears and no event is posted to the user's window.
    @MainActor private static func expectPointerEvents(in window: NSWindow, host: NSHostingView<AnyView>, at point: NSPoint,
                                                        expected: ShelfPointerView, log: ShelfPointerLog) throws {
        let container = try #require(host.superview)
        #expect(expected.bounds.contains(point), "The test point must be inside \(expected.id).")
        let windowPoint = expected.convert(point, to: nil)
        let hit = host.hitTest(container.convert(windowPoint, from: nil))
        #expect(hit === expected, "\(expected.id) at \(point) hit \(String(describing: hit.map { type(of: $0) }))")
        guard let hit, hit === expected else { return }
        log.received.removeAll()
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .mouseMoved] {
            let actual = try #require(NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            switch type {
            case .leftMouseDown: hit.mouseDown(with: actual)
            case .rightMouseDown: hit.rightMouseDown(with: actual)
            default: hit.mouseMoved(with: actual)
            }
        }
        #expect(log.received == [.leftMouseDown, .rightMouseDown, .mouseMoved])
    }
}

private struct ShelfPointerItem: Identifiable {
    let id: Int
    static let examples = (0..<8).map { Self(id: $0) }
}

@MainActor private final class ShelfPointerLog {
    var views: [String: [ShelfPointerView]] = [:]
    func view(_ id: String, in window: NSWindow) -> ShelfPointerView? {
        views[id]?.last { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
    }
    var received: [NSEvent.EventType] = []
}

private struct ShelfPointerProbe: NSViewRepresentable {
    let id: String
    let events: ShelfPointerLog

    func makeNSView(context: Context) -> ShelfPointerView {
        let view = ShelfPointerView(frame: .zero)
        view.id = id
        view.events = events
        events.views[id, default: []].append(view)
        return view
    }

    func updateNSView(_ view: ShelfPointerView, context: Context) {}
}

@MainActor private final class ShelfPointerView: NSView {
    var id = ""
    weak var events: ShelfPointerLog?

    override func mouseDown(with event: NSEvent) { events?.received.append(event.type) }
    override func rightMouseDown(with event: NSEvent) { events?.received.append(event.type) }
    override func mouseMoved(with event: NSEvent) { events?.received.append(event.type) }
}
