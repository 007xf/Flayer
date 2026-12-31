import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Flayer

/// The title page of 影视 as its hosts put it up: with the window's top row, over a page that has a ground of its own, on a real store.
@Suite("VOD title page and source manager in their hosts", .serialized)
@MainActor struct VodDetailWindowTests {
    private func source(_ name: String) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(name.lowercased()).example.invalid")!, enabled: true)
    }

    private func title(_ sources: [VodSource]) -> VodTitle {
        let offers = sources.map { source in
            VodOffer(source: source, vodID: "fixture", title: "时轨之门", year: 2024, lines: (0..<3).map { line in // l10n-ignore
                VodPlayLine(index: line, name: "HD\(line)", episodes: (1...80).map {
                    VodEpisode(number: $0, label: "\($0)", streamURL: URL(string: "https://v.example.invalid/\(source.name)/\(line)/\($0).mp4")!)
                })
            }, detailLoaded: true)
        }
        return VodTitle(id: "fixture", titleKey: PlayerChromeFixture.titleKey, title: "时轨之门", year: 2024, offers: offers) // l10n-ignore
    }

    private func scroll(_ stage: RoomPageStage, to y: CGFloat) async throws {
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap { find($0) }.first }
        let scroll = try #require(find(stage.host)), document = try #require(scroll.documentView)
        let clip = scroll.contentView
        try #require(document.isFlipped && document.bounds.height > clip.bounds.height + y)
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
        await stage.settle()
    }

    private static let size = CGSize(width: 1180, height: 500)

    // MARK: The top row

    @Test func theTopRowOfTheWindowGetsBackTitleAndPlayAndTheyWork() async throws {
        let f = try PlayerChromeFixture(), a = source("A"), bar = RoomBarModel()
        f.prefs.value.vodSources = [a]
        let store = f.session.vod
        store.openDetail(for: title([a]), autoProbe: false)
        let layer = VodDetailLayer(session: f.session, layout: HomeLayout.frame(windowWidth: Self.size.width), page: .vod, selectPage: { _ in })
        let stage = await RoomPageStage(layer.environment(\.roomBar, bar), size: Self.size)
        defer { stage.close() }
        let rest = try #require(bar.items?.detail)
        #expect(bar.items?.page == .vod && rest.backTitle == FL("影视") && rest.backLabel == FL("返回影视"))
        #expect(rest.stickyTitle == nil && rest.play == nil, "the page's own buttons are on screen")
        #expect(stage.frames["home.top.back"] == nil, "the window draws the row, not the page")

        try await scroll(stage, to: 420)
        #expect(await stage.until { bar.items?.detail?.play != nil })
        let moved = try #require(bar.items?.detail), play = try #require(moved.play)
        #expect(moved.stickyTitle == "时轨之门" && play.isEnabled) // l10n-ignore
        play.action()
        f.session.cancelOpen()
        #expect(store.storedItem(for: PlayerChromeFixture.url(episode: 1, in: store))?.sourceID == a.id)
        moved.back()
        #expect(store.selectedTitle == nil)
    }

    /// Nothing of the row looks different after the title has got another source and its line was chosen: the row keeps its closure.
    @Test func thePlayButtonOfTheTopRowPlaysTheLineThatIsChosenNow() async throws {
        let f = try PlayerChromeFixture(), a = source("A"), b = source("B"), bar = RoomBarModel()
        f.prefs.value.vodSources = [a, b]
        let store = f.session.vod
        store.openDetail(for: title([a]), autoProbe: false)
        let layer = VodDetailLayer(session: f.session, layout: HomeLayout.frame(windowWidth: Self.size.width), page: .vod, selectPage: { _ in })
        let stage = await RoomPageStage(layer.environment(\.roomBar, bar), size: Self.size)
        defer { stage.close() }
        try await scroll(stage, to: 420)
        #expect(await stage.until { bar.items?.detail?.play != nil })
        let look = try #require(bar.items?.detail?.look)

        // As 从其他源查找线路 does when it has found something: the same title with one source more.
        let found = title([a, b])
        store.openDetail(for: found, autoProbe: false)
        let line = try #require(VodDetailRules.allSelections(found).first { $0.sourceID == b.id })
        // The answer says whether something that plays was opened again; nothing plays here.
        store.switchLine(line, for: found)
        #expect(store.manualSelections[found.titleKey] == line)
        await stage.settle()
        #expect(bar.items?.detail?.look == look, "the row did not change")
        try #require(bar.items?.detail?.play).action()
        f.session.cancelOpen()
        #expect(store.playingTitle?.offers.count == 2)
        #expect(store.storedItem(for: PlayerChromeFixture.url(episode: 1, in: store))?.sourceID == b.id, "the line chosen now, not the one the row was made with")
    }

    // MARK: The ground

    /// A page with a ground of its own under the layer, wired as `VodDetailLayer.focus` says.
    private struct Page: View {
        let session: FlayerSession
        let own: RoomFocus
        @StateObject private var detailFocus = FlayerLocal(RoomFocus.clear)

        var body: some View {
            let isOpen = session.vod.selectedTitle != nil
            ZStack {
                Color.clear
                    .roomSubject(isOpen ? nil : RoomSubject(id: "page", source: .pictures(still: nil, poster: nil)))
                    .roomFocus(isOpen ? detailFocus.value : own)
                if isOpen {
                    VodDetailLayer(session: session, layout: HomeLayout.frame(windowWidth: VodDetailWindowTests.size.width), page: .vod, selectPage: { _ in }, focus: detailFocus)
                }
            }
            .onChange(of: isOpen) { detailFocus.value = .clear }
        }
    }

    @Test(arguments: [RoomFocus.clear, .soft], [false, true])
    func thePageUnderTheLayerHasItsGroundAgainWhenItCloses(_ own: RoomFocus, scrolled: Bool) async throws {
        let f = try PlayerChromeFixture(), a = source("A"), ground = RoomStage()
        f.prefs.value.vodSources = [a]
        let store = f.session.vod
        let stage = await RoomPageStage(Page(session: f.session, own: own).environment(\.roomStage, ground).environment(\.roomBar, RoomBarModel()), size: Self.size)
        defer { stage.close() }
        #expect(ground.subject.id == "page" && ground.focus == own)
        store.openDetail(for: title([a]), autoProbe: false)
        #expect(await stage.until { ground.subject.id != "page" && ground.focus == .clear }, "the title has the ground, in focus")
        if scrolled {
            try await scroll(stage, to: 420)
            #expect(await stage.until { ground.focus == .soft })
        }
        store.closeDetail()
        #expect(await stage.until { ground.subject.id == "page" && ground.focus == own }, "\(ground.subject.id) \(ground.focus)")
    }

    // MARK: The source manager

    /// Replaces a method of AppKit for as long as `body` runs. A menu would otherwise wait for the real pointer.
    private func replacing(_ type: AnyClass, _ selector: Selector, with block: Any, _ body: () async throws -> Void) async throws {
        let method = try #require(class_getInstanceMethod(type, selector))
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { imp_removeBlock(method_setImplementation(method, original)) }
        try await body()
    }

    private func manager(_ f: PlayerChromeFixture) async -> RoomPageStage {
        await RoomPageStage(VodSourceManagerSheet(session: f.session, focusAddress: false, isDialog: true, close: {}).environment(\.roomDialogRoom, 700)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top), size: CGSize(width: FlayerMetrics.vodSourceSheetWidth, height: 700))
    }

    @Test func theSwitchAndTheMenuOfARowAnswerInTheWholePanel() async throws {
        let f = try PlayerChromeFixture()
        f.prefs.value.vodSources = [source("A"), source("B"), source("C")]
        let stage = await manager(f)
        defer { stage.close() }
        let row = try #require(stage.frames["vod.source.rows.1"])
        #expect(f.session.vod.sources.map(\.enabled) == [true, true, true])
        try await stage.click(at: CGPoint(x: row.maxX - FlayerMetrics.vodSourceMarkerWidth / 2, y: row.midY))
        #expect(await stage.until { f.session.vod.sources.map(\.enabled) == [true, false, true] }, "\(f.session.vod.sources.map(\.enabled))")

        var opened: [[String]] = []
        let open: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in opened.append(menu.items.map(\.title)); return true }
        try await replacing(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:)), with: open) {
            try await stage.click(at: CGPoint(x: row.maxX - FlayerMetrics.vodSourceMarkerWidth - FlayerSpace.sm - FlayerMetrics.rowButton / 2, y: row.midY))
        }
        #expect(opened.count == 1 && opened.first?.contains(VodSourceAction.moveUp.title) == true, "\(opened)")
    }

    /// Only what AppKit asks of the one who drops.
    private final class Drop: NSObject, NSDraggingInfo {
        let draggingDestinationWindow: NSWindow?
        let draggingLocation: NSPoint
        let draggingPasteboard: NSPasteboard
        let draggingSourceOperationMask: NSDragOperation = [.copy, .move, .generic]
        let draggedImageLocation = NSPoint.zero
        let draggedImage: NSImage? = nil
        let draggingSource: Any? = nil
        let draggingSequenceNumber = 7_301
        var draggingFormation = NSDraggingFormation.none
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        let springLoadingHighlight = NSSpringLoadingHighlight.none

        init(_ pasteboard: NSPasteboard, window: NSWindow, at point: NSPoint) {
            draggingPasteboard = pasteboard; draggingDestinationWindow = window; draggingLocation = point
        }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    /// What a row carries is let go over another row. Only the drop is acted out: a drag that begins, even in a test, is one of the whole
    /// system's and holds the process until a button of the real mouse goes up.
    @Test func aRowDroppedOnAnotherOfTheWholePanelTakesItsPlace() async throws {
        let f = try PlayerChromeFixture()
        f.prefs.value.vodSources = [source("A"), source("B"), source("C")]
        let stage = await manager(f)
        defer { stage.close() }
        let to = try #require(stage.frames["vod.source.rows.2"])
        func names() -> [String] { f.session.vod.sources.map(\.name) }
        func board(_ data: Data, _ type: String) -> NSPasteboard {
            let board = NSPasteboard(name: .init("flayer-test-\(UUID().uuidString)"))
            board.clearContents()
            board.setData(data, forType: .init(type))
            return board
        }
        func drop(_ board: NSPasteboard) async -> Bool {
            let point = NSPoint(x: to.midX, y: stage.host.bounds.height - to.midY)
            let drop = Drop(board, window: stage.window, at: point)
            // SwiftUI gives every place that takes something a view of its own; AppKit asks the one under the pointer.
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            guard let row = all(stage.host).last(where: { !$0.registeredDraggedTypes.isEmpty && $0.convert($0.bounds, to: nil).contains(point) }) else { return false }
            let taken = row.draggingEntered(drop) != [] && row.draggingUpdated(drop) != [] && row.prepareForDragOperation(drop) && row.performDragOperation(drop)
            await stage.settle()
            return taken
        }
        let first = try #require(f.session.vod.sources.first)
        // The identifier as text, which is what a row carried before, is nothing to a row.
        let text = board(Data(first.id.uuidString.utf8), "public.utf8-plain-text")
        defer { text.releaseGlobally() }
        #expect(await drop(text) == false && names() == ["A", "B", "C"])

        let own = board(try VodSourceRowToken.encoder().encode(VodSourceRowToken(id: first.id)), VodSourceRowToken.type.identifier)
        defer { own.releaseGlobally() }
        let foreign = board(try PropertyListSerialization.data(fromPropertyList: ["id": first.id.uuidString], format: .binary, options: 0), VodSourceRowToken.type.identifier)
        defer { foreign.releaseGlobally() }
        _ = await drop(foreign)
        #expect(names() == ["A", "B", "C"], "only what a row wrote")
        #expect(await drop(own))
        #expect(await stage.until { names() == ["B", "C", "A"] }, "\(names())")
    }

    /// Nothing that a text field, here or in another application, would take. Asked of the very function the row gives to `draggable`: a
    /// drag that begins, even in a test, is one of the whole system's.
    @Test func whatARowCarriesIsNoText() throws {
        let id = UUID(), carried = VodSourceRowDrag.carried(by: id)
        #expect((carried as Any) as? VodSourceRowToken == VodSourceRowToken(id: id), "\(type(of: carried))")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Flayer/Flayer/Features/Vod/VodSourceManagerView.swift"), encoding: .utf8)
        let drags = source.components(separatedBy: "\n").filter { $0.contains(".draggable(") }.map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(drags == [".draggable(Self.carried(by: id))"], "the row hands over nothing else: \(drags)")
        let provider = NSItemProvider()
        provider.register(carried)
        #expect(provider.registeredTypeIdentifiers == [VodSourceRowToken.type.identifier])
        #expect(!provider.hasItemConformingToTypeIdentifier("public.text") && !VodSourceRowToken.type.conforms(to: .text))
    }
}

private extension PlayerChromeFixture {
    /// The address the store keeps an episode of the open title under.
    @MainActor static func url(episode: Int, in store: VodStore) -> URL {
        store.itemStore.records(forTitleKey: titleKey).first { $0.episode == episode }.flatMap { URL(string: $0.path) } ?? url(episode: episode)
    }
}
