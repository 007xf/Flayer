import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Fixes from the designer's review of the C4 renders: home overlays, dialogs and inspector lists.
@Suite("Review fixes: home, overlays, dialogs", .serialized)
@MainActor struct FlayerLaneXFixTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer/Flayer")

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func pump(_ seconds: Double = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }

    // MARK: F1

    @Test func theWashRunsUnderTheTitleBar() throws {
        let view = try Self.source("Chrome/HomeView.swift")
        let wash = try #require(view.range(of: "private func wash(model:"))
        let scroller = try #require(view.range(of: "private func scroller("))
        let body = String(view[wash.lowerBound..<scroller.lowerBound])
        #expect(body.components(separatedBy: ".ignoresSafeArea(.container, edges: .top)").count == 3, "both washes (poster and first launch)")
        #expect(try Self.source("Chrome/HomeSidebar.swift").contains(".ignoresSafeArea(.container, edges: .top)"), "the scrolled top row's material too")
    }

    // MARK: F2

    @Test func equalHeightRowArithmetic() {
        #expect(FlayerEqualHeightRow.rowHeight([70, 81, 70]) == 81 && FlayerEqualHeightRow.rowHeight([]) == 0)
        #expect(FlayerEqualHeightRow.childWidth(total: 804, count: 3, spacing: 12) == 260)
        #expect(FlayerEqualHeightRow.childWidth(total: 300, count: 3, spacing: 12, axis: .vertical) == 300)
    }

    private final class Heights { var values: [Int: CGFloat] = [:] }

    private struct HeightKey: PreferenceKey {
        static let defaultValue: [Int: CGFloat] = [:]
        static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) { value.merge(nextValue()) { $1 } }
    }

    @Test func cardsInOneRowShareTheHeightOfTheTallest() { sharedHeights(axis: .horizontal) }
    @Test func cardsInOneColumnShareTheHeightOfTheTallest() { sharedHeights(axis: .vertical) }

    private func sharedHeights(axis: Axis) {
        _ = NSApplication.shared
        let captions = ["short", "a much longer caption that has to wrap onto a second and a third line in a narrow card", "short"]
        let heights = Heights()
        let row = FlayerEqualHeightRow(spacing: FlayerMetrics.homeCardRowGap, axis: axis) {
            ForEach(Array(captions.enumerated()), id: \.offset) { index, caption in
                FlayerActionCard(symbol: "folder", title: "Title", caption: caption, layout: axis == .vertical ? .horizontal : .vertical, fillsHeight: true) {}
                    .background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: [index: $0.size.height]) })
            }
        }
        .onPreferenceChange(HeightKey.self) { heights.values = $0 }
        .frame(width: axis == .vertical ? 260 : 600)
        let host = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        pump()
        #expect(heights.values.count == 3)
        let tallest = heights.values.values.max() ?? 0
        let one = FlayerActionCard(symbol: "folder", title: "Title", caption: "short", layout: axis == .vertical ? .horizontal : .vertical) {}
        let own = NSHostingView(rootView: one.frame(width: axis == .vertical ? 260 : 192)).fittingSize.height
        #expect(tallest > own + 10, "the long caption made one card taller (\(tallest) against \(own))")
        for value in heights.values.values { #expect(abs(value - tallest) < 0.5, "every card has the tallest height: \(heights.values)") }
    }

    // MARK: F3

    private final class PageBox: ObservableObject { @Published var page = HomePage.home }

    private struct PageProbe: View {
        @ObservedObject var box: PageBox
        var body: some View {
            HomePageScroll(page: box.page) {
                VStack(spacing: 0) { Color.blue.frame(height: 4000) }
            }
        }
    }

    @Test func aPageNeverOpensWithAnotherPagesOffset() throws {
        _ = NSApplication.shared
        let box = PageBox()
        let host = NSHostingView(rootView: PageProbe(box: box).frame(width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        pump()
        let first = try #require(scrollViews(in: host).first)
        first.contentView.scroll(to: NSPoint(x: 0, y: 900))
        first.reflectScrolledClipView(first.contentView)
        #expect(first.contentView.bounds.origin.y > 800, "the home page is scrolled")
        box.page = .recents
        host.layoutSubtreeIfNeeded()
        pump()
        let second = try #require(scrollViews(in: host).first)
        #expect(abs(second.contentView.bounds.origin.y) < 1, "最近播放 opens at its own top, not at \(second.contentView.bounds.origin.y)")
        second.contentView.scroll(to: NSPoint(x: 0, y: 500))
        second.reflectScrolledClipView(second.contentView)
        box.page = .home
        host.layoutSubtreeIfNeeded()
        pump()
        let third = try #require(scrollViews(in: host).first)
        #expect(abs(third.contentView.bounds.origin.y) < 1, "and the way back does not inherit 最近播放's offset either")
    }

    // MARK: F5, F6, F7, F8, F15 (source rules)

    @Test func sceneGridIsNotLazyAndCaptionsAreOneLine() throws {
        let panels = try Self.source("Features/BrowserPanels.swift")
        let scene = try #require(panels.range(of: "struct SceneBrowserView"))
        let favourites = try #require(panels.range(of: "// MARK: - Favorites"))
        let body = String(panels[scene.lowerBound..<favourites.lowerBound])
        #expect(!body.contains("LazyVGrid") && body.contains(".lineLimit(1).truncationMode(.tail)"))
        #expect(FlayerMetrics.sceneGridMinHeight + 100 >= FlayerMetrics.emptyStateMinHeight)
        let layout = SceneBrowserView.columns(innerWidth: FlayerMetrics.sceneSheetWidth - FlayerSpace.xl * 2)
        #expect(layout.count >= 1 && layout.width >= FlayerMetrics.sceneThumbMinWidth)
        #expect(SceneBrowserView.fitsWithoutScrolling(count: 7) && !SceneBrowserView.fitsWithoutScrolling(count: 48), "a few scenes size the sheet, many scroll")
    }

    @Test func matchDialogStatesUseTheComposedEmptyBlock() throws {
        let dialog = try Self.source("Dialogs/HomeMatchDialog.swift")
        #expect(dialog.contains("FlayerEmptyState(") && !dialog.contains("FlayerGlyph.display") && !dialog.contains("FlayerCapsuleButton"))
        #expect(dialog.contains("FlayerMetrics.matchListHeight"), "the plate keeps one height")
    }

    @Test func destinationNameMayWrapBeforeItIsCut() throws {
        // Round 2 (D14): two lines, cut in the middle by FlayerPathLabel (was three lines wrapped at any character).
        #expect(FlayerMetrics.destinationNameLines == 2)
        #expect(try Self.source("Dialogs/FlayerDialogHost.swift").contains("maxLines: FlayerMetrics.destinationNameLines"))
    }

    @Test func menuCapsulesCarryAChevron() throws {
        #expect(FlayerMetrics.menuCapsuleChevron == 10)
        let shader = try Self.source("Dialogs/FlayerShaderChainDialog.swift")
        #expect(shader.contains("FlayerMenuCapsuleLabel(title: FL(\"添加着色器\")") && shader.contains("FlayerMenuCapsuleLabel(title: FL(\"载入预设\")"))
    }

    @Test func inspectorChoiceListsShowTheTrailingCheck() throws {
        let inspector = try Self.source("Inspector/InspectorView.swift")
        let choiceRows = inspector.components(separatedBy: "\n").filter { $0.contains("isSelected:") && $0.contains("FlayerRow(") || $0.contains("isSelected: model.currentChapterIndex") || $0.contains("isSelected: quality.") || $0.contains("isSelected: variant.") }
        #expect(choiceRows.count >= 9)
        for line in choiceRows { #expect(line.contains("showsCheckmark: true"), "\(line)") }
        // The playing item of the playlist is marked by its glyph only.
        #expect(!(inspector.components(separatedBy: "\n").first { $0.contains("isPlaying: index == playlist.currentIndex") } ?? "").contains("showsCheckmark"))
    }

    // MARK: F12

    @Test func aPanelOverTheHomeSurfaceHidesWhatIsBehindIt() throws {
        _ = NSApplication.shared
        func center(under: Color, dark: Bool) throws -> [Int] {
            let panel = Color.clear.frame(width: 60, height: 60).flayerGlass(.chrome, cornerRadius: 8)
            let view = ZStack { under; panel }
                .frame(width: 100, height: 100)
                .environment(\.flayerFamily, .surface)
                .environment(\.flayerSnapshot, FlayerSnapshotContext())
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let color = try #require(rep.colorAt(x: 50, y: 50)?.usingColorSpace(.sRGB))
            return [Int((color.redComponent * 255).rounded()), Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded())]
        }
        for dark in [false, true] {
            let overBlack = try center(under: .black, dark: dark)
            let overWhite = try center(under: .white, dark: dark)
            let overPoster = try center(under: .orange, dark: dark)
            #expect(overBlack == overWhite && overBlack == overPoster, "the panel is opaque (dark \(dark)): \(overBlack) \(overWhite) \(overPoster)")
        }
    }
}
