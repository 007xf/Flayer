import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// The three dialogs with a layout of their own whose content comes in after they have opened: the offline episodes, the file organizer
/// and the sources of the cinema. German and the largest text, as they are really shown (`FlayerDialog`).
@Suite("Dialogs that fill up after they have opened", .serialized, LeavesNoDialog(), OfflineDiskIsolation())
@MainActor struct RoomDialogFeatureTests {
    private static let low = CGSize(width: FlayerMetrics.minimumWindow.width, height: FlayerMetrics.minimumWindow.height)
    /// Higher than any of them, and than many a screen.
    private static let high = CGSize(width: 1000, height: 1500)

    /// As large as it is asked to be: the system would fit a titled window into the screen.
    private final class Host: NSWindow {
        override var canBecomeKey: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect.size == Self.high ? frameRect : super.constrainFrameRect(frameRect, to: screen) }
        static let high = RoomDialogFeatureTests.high
    }

    private func window(_ size: CGSize) -> NSWindow {
        _ = NSApplication.shared
        let window = Host(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.setFrame(NSRect(origin: NSPoint(x: 40, y: 40), size: size), display: false)
        window.orderFront(nil)
        return window
    }

    private func settle(_ seconds: Double = 0.02) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func until(_ condition: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now > end { return false }
            await settle()
        }
        return true
    }

    /// German, the largest text, for this process and this task.
    private func inLargeGerman(_ body: () async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("dialog-features")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
        store.value.interfaceTextSize = .largest
        FlayerPreferencesStore.setProcessWideStore(store)
        defer { FlayerPreferencesStore.setProcessWideStore(nil) }
        try await FlayerPreferencesStore.$scopedStore.withValue(store) {
            try await FlayerL10n.$override.withValue(.de) { try await body() }
        }
    }

    /// A dialog shown by `FlayerDialog`, with the places its buttons report.
    @MainActor private final class Shown {
        let host: NSWindow
        let name: String
        private(set) var panel: NSPanel?
        private(set) var hasEnded = false
        var frames: [String: CGRect] = [:]

        init<V: View>(_ name: String, over host: NSWindow, width: CGFloat, @ViewBuilder content: @escaping (_ finish: @escaping (Bool?) -> Void) -> V) {
            self.host = host
            self.name = name
            Task { @MainActor in
                let _: Bool? = await FlayerDialog.run(window: host, width: width, presented: { self.panel = $0 }) { finish in
                    content(finish).environment(\.flayerLayoutProbe) { [weak self] in self?.frames[$0] = $1 }
                }
                self.hasEnded = true
            }
        }

        func layOut() async {
            for _ in 0..<10 { panel?.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(20)) }
        }

        /// The place of a button's words in the dialog, from the upper left; nil and a failure when they are not there.
        func place(_ title: String, line: Int = #line) -> CGRect? {
            let found = frames["flayer.pill.label." + title] ?? frames[title]
            #expect(found != nil, "\(name): no button \(title) (line \(line))")
            return found
        }

        /// Every one of these buttons lies in the window, below the strip that moves it.
        func expectInSight(_ titles: [String], line: Int = #line) {
            guard let panel else { Issue.record("\(name): not shown"); return }
            // The system does not let a window be higher than the screen; only the low one is where it was put.
            #expect(panel.parent === host && panel.sheetParent == nil && (panel.frame.size == host.frame.size || host.frame.size == RoomDialogFeatureTests.high), "\(name) lies over its window, \(panel.frame) \(host.frame) (line \(line))")
            let strip = host.frame.height - host.contentLayoutRect.maxY
            let sight = CGRect(x: 0, y: strip, width: host.frame.width, height: host.frame.height - strip)
            for title in titles {
                guard let words = place(title, line: line) else { continue }
                print("dialog \(name) \(Int(host.frame.height)) \(title): \(words)")
                // Half of a button's height is above and below the middle of its words.
                let button = CGRect(x: words.minX, y: words.midY - RoomMetrics.heroButton / 2, width: words.width, height: RoomMetrics.heroButton)
                #expect(sight.contains(button), "\(name): \(title) at \(button), in sight is \(sight) (line \(line))")
            }
        }

        /// The dialog's own scroll view: the first one is that of the stage it stands on.
        func scrolls() -> [Bool] {
            func all(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(all) }
            return (panel?.contentView).map(all)?.prefix(2).map { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 0.5 } ?? []
        }
    }

    /// Clicks there until the condition holds: what is on the screen may still be on its way in.
    private func click(_ place: CGRect, in panel: NSWindow, until condition: () -> Bool) async throws -> Bool {
        let at = NSPoint(x: place.midX, y: panel.frame.height - place.midY)
        for _ in 0..<40 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                                pressure: type == .leftMouseDown ? 1 : 0)))
            }
            await settle(0.1)
            if condition() { return true }
        }
        return false
    }

    /// The same dialog from the product's own entry: it lies over its window, and a click where the button was measured ends it.
    private func expectRealOneEnds(_ name: String, over host: NSWindow, at place: CGRect, isOpen: () -> Bool, open: () -> Void) async throws {
        open()
        #expect(await until { FlayerDialog.frontDialogWindow != nil })
        let panel = try #require(FlayerDialog.frontDialogWindow)
        #expect(panel.parent === host && panel.frame.size == host.frame.size, "\(name), from its own entry")
        await settle(0.6)
        let ended = try await click(place, in: panel) { !isOpen() }
        #expect(ended, "\(name): the click at \(place) ends it")
        if !ended { panel.close() }
        #expect(await until { !isOpen() && FlayerDialog.frontDialogWindow == nil })
    }

    // MARK: The offline episodes

    private func offline(over host: NSWindow, model: OfflineEpisodesSheetModel) -> Shown {
        Shown("offline", over: host, width: FlayerMetrics.dialogWideWidth) { finish in
            RoomToolWindow(stage: nil) { OfflineEpisodesSheetBody(model: model, close: { finish(true) }) }
        }
    }

    private func filledOffline() -> OfflineEpisodesSheetModel {
        var backend = OfflineEpisodesBackend.inert
        backend.load = { OfflineEpisodesSheetFixture.full() }
        return OfflineEpisodesSheetModel(backend: backend)
    }

    @Test func theOfflineEpisodesKeepTheirButtonsInTheLowestWindow() async throws {
        try await inLargeGerman {
            let host = window(Self.low); defer { host.close() }
            let model = filledOffline(), dialog = offline(over: host, model: model)
            #expect(await until { dialog.panel != nil })
            defer { dialog.panel?.close() }
            await model.load()
            await dialog.layOut()
            dialog.expectInSight([FL("完成")])
            #expect(dialog.scrolls() == [false, true], "the page scrolls, the stage under it does not")
            let done = dialog.place(FL("完成"))
            let row = try #require(model.data.copies.first { !$0.isPinned })
            model.askDelete(row.id)
            await dialog.layOut()
            dialog.expectInSight([FL("取消"), FL("删除", context: "offline copy")])
            model.cancelDelete()
            await dialog.layOut()
            if let done, let panel = dialog.panel { #expect(try await click(done, in: panel) { dialog.hasEnded }) }
            dialog.panel?.close()
            #expect(await until { dialog.hasEnded && FlayerDialog.frontDialogWindow == nil })

            let made = try FormSessions.make(cinema: false, organizer: false)
            defer { FormSessions.clean(made) }
            made.prefs.value.offlinePrefetchEnabled = true
            let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: URL(string: "https://dav.example.com/dav")!, permission: .clearPersonalFileExport,
                                                       version: { _ in throw OfflineEpisodeError.unsupported })
            let service = try made.session.offline.service()
            try await service.setPolicy(.init(nextCount: 2), for: "fixture-series", source: source)
            try await expectRealOneEnds("offline", over: host, at: try #require(done), isOpen: { !OfflineEpisodesSheet.mayPresent(session: made.session) }) {
                OfflineEpisodesSheet.present(session: made.session, window: host)
            }
            try await service.setPolicy(.init(nextCount: 0), for: "fixture-series", source: source)
        }
    }

    // MARK: The file organizer

    /// One page of the form after the other, in one dialog.
    @MainActor private final class Pages: ObservableObject { @Published var model = FileOrganizerFixture.checking() }

    private struct PagesView: View {
        @ObservedObject var pages: Pages
        var body: some View { FileOrganizerView(model: pages.model).id(ObjectIdentifier(pages.model)) }
    }

    private func organizer(over host: NSWindow, pages: Pages) -> Shown {
        Shown("organizer", over: host, width: FlayerMetrics.dialogWideWidth) { _ in PagesView(pages: pages) }
    }

    private func field(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.field(in: $0) }.first
    }

    @Test func theOrganizerKeepsItsButtonsInTheLowestWindowOnEveryPage() async throws {
        try await inLargeGerman {
            let host = window(Self.low); defer { host.close() }
            let pages = Pages(), dialog = organizer(over: host, pages: pages)
            #expect(await until { dialog.panel != nil })
            defer { dialog.panel?.close() }
            await dialog.layOut()
            dialog.expectInSight([FL("取消")])
            let preview = FileOrganizerFixture.preview(), count = preview.preview?.rows.count ?? 0
            let shown: [(FileOrganizerModel, [String])] = [
                (preview, [FL("返回修改"), FL("取消"), FL("整理 \(count) 个文件")]),
                (FileOrganizerFixture.quarantinePreview(), [FL("返回修改"), FL("取消"), FL("移到隔离区")]),
                (FileOrganizerFixture.result(), [FL("移到可恢复的隔离区…"), FL("撤回"), FL("完成")]),
                (FileOrganizerFixture.recoveryNeeded(), [FL("稍后处理"), FL("继续处理")]),
                (FileOrganizerFixture.history(), [FL("完成")]),
                (FileOrganizerFixture.plan(), [FL("取消"), FL("预览更改")]),
            ]
            for (model, buttons) in shown {
                dialog.frames = [:]
                pages.model = model
                await dialog.layOut()
                dialog.expectInSight(buttons)
            }
            #expect(dialog.scrolls() == [false, true])

            // What was typed, and the keyboard, stay when the window gets room for the whole page.
            let filter = try #require(field(in: dialog.panel?.contentView))
            #expect(dialog.panel?.makeFirstResponder(filter) == true)
            let editor = try #require(dialog.panel?.firstResponder as? NSTextView)
            editor.insertText("mkv", replacementRange: NSRange(location: NSNotFound, length: 0))
            host.setFrame(NSRect(origin: host.frame.origin, size: Self.high), display: false)
            await dialog.layOut()
            #expect(pages.model.filter == "mkv" && filter.stringValue == "mkv" && dialog.panel?.firstResponder === editor)
            #expect(dialog.scrolls() == [false, false])
            dialog.panel?.close()
            #expect(await until { dialog.hasEnded && FlayerDialog.frontDialogWindow == nil })
            host.setFrame(NSRect(origin: host.frame.origin, size: Self.low), display: false)

            let made = try FormSessions.make()
            defer { FormSessions.clean(made) }
            let media = made.folder.appendingPathComponent("media", isDirectory: true)
            try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
            for name in ["A.mkv", "B.mkv"] { try Data("fixture".utf8).write(to: media.appendingPathComponent(name)) }
            let source = CinemaSource(kind: .localFolder, name: "晴空物语", path: media.resolvingSymlinksInPath().path) // l10n-ignore
            let probe = FileOrganizerModel(source: source, services: .live(session: made.session, source: source))
            await probe.start()
            #expect(probe.page == .files && probe.files.count == 2, "\(probe.page)")
            await probe.close()
            // The real form is filled by the main loop, outside the language of this task: it is measured in the language it then has.
            try await FlayerL10n.$override.withValue(.zhHans) {
                let pages = Pages(), measured = organizer(over: host, pages: pages)
                pages.model = FileOrganizerFixture.plan()
                #expect(await until { measured.panel != nil })
                await measured.layOut()
                let cancel = measured.place(FL("取消"))
                measured.panel?.close()
                #expect(await until { measured.hasEnded && FlayerDialog.frontDialogWindow == nil })
                try await expectRealOneEnds("organizer", over: host, at: try #require(cancel), isOpen: { FileOrganizerDialog.isOpen }) {
                    FileOrganizerDialog.present(session: made.session, source: source, window: host, startOn: .plan)
                }
            }
        }
    }

    // MARK: The sources of the cinema

    /// A cinema on the session's own temporary library with two folders as sources, which it has not read yet.
    private func withCinema(_ body: (FlayerSession) async throws -> Void) async throws {
        let made = try FormSessions.make(organizer: false)
        defer { FormSessions.clean(made) }
        let library = made.session.controller.library
        let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
        let artwork = CinemaArtworkService(posters: FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true), allowsOnlineEnrichment: { false },
                                           isPassive: true, artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
        let service = CinemaService(library: library, store: store, artwork: artwork, preferencesProvider: { made.prefs },
                                    drivesProvider: { RemoteDriveRegistry() }, mountedSharesProvider: { [] })
        made.session.cinemaStorage = service
        defer { service.stop() }
        for name in ["晴空物语", "雾港的回声"] { // l10n-ignore
            let folder = made.folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try store.upsertSource(CinemaSource(kind: .localFolder, name: name, path: folder.resolvingSymlinksInPath().path))
        }
        try await body(made.session)
    }

    private func sources(over host: NSWindow, session: FlayerSession, tab: CinemaSourcesTab) -> Shown {
        Shown("sources", over: host, width: FlayerMetrics.cinemaSourcesDialogWidth) { finish in
            CinemaSourcesDialog(session: session, initialTab: tab) { finish(true) }
        }
    }

    @Test func theSourcesKeepTheirButtonsInTheLowestWindow() async throws {
        try await inLargeGerman {
            try await withCinema { session in
                let host = window(Self.low); defer { host.close() }
                var done: CGRect?
                for (tab, buttons) in [(CinemaSourcesTab.removed, [FL("全部恢复"), FL("完成")]),
                                       (.sources, [FL("添加文件夹…"), "cinema.sources.addDrive", FL("全部扫描"), FL("完成")])] {
                    let dialog = sources(over: host, session: session, tab: tab)
                    #expect(await until { dialog.panel != nil })
                    defer { dialog.panel?.close() }
                    #expect(await until { session.cinema.sources.count == 2 && session.cinema.scanningSourceIDs.isEmpty })
                    await dialog.layOut()
                    dialog.expectInSight(buttons)
                    #expect(dialog.scrolls() == [false, true])
                    done = dialog.place(FL("完成"))
                    dialog.panel?.close()
                    #expect(await until { dialog.hasEnded && FlayerDialog.frontDialogWindow == nil })
                }
                session.window = host
                try await expectRealOneEnds("sources", over: host, at: try #require(done), isOpen: { session.cinemaPage.sourcesFormOpen }) {
                    session.presentCinemaSources()
                }
            }
        }
    }

    // MARK: A window with room

    /// Nothing scrolls, and the buttons lie where they lay before the dialogs could give way: under the content with the old gap.
    @Test func inAHighWindowNothingScrolls() async throws {
        try await inLargeGerman {
            let host = window(Self.high); defer { host.close() }
            let model = filledOffline(), offline = offline(over: host, model: model)
            #expect(await until { offline.panel != nil })
            await model.load()
            await offline.layOut()
            offline.expectInSight([FL("完成")])
            #expect(offline.scrolls() == [false, false])
            offline.panel?.close()
            #expect(await until { offline.hasEnded })

            let pages = Pages(), organizer = organizer(over: host, pages: pages)
            #expect(await until { organizer.panel != nil })
            for (model, buttons) in [(FileOrganizerFixture.preview(), [FL("取消")]), (FileOrganizerFixture.result(), [FL("完成")]),
                                     (FileOrganizerFixture.plan(), [FL("取消"), FL("预览更改")])] {
                organizer.frames = [:]
                pages.model = model
                await organizer.layOut()
                organizer.expectInSight(buttons)
                #expect(organizer.scrolls() == [false, false])
            }
            organizer.panel?.close()
            #expect(await until { organizer.hasEnded })

            try await withCinema { session in
                let sources = sources(over: host, session: session, tab: .sources)
                #expect(await until { sources.panel != nil && session.cinema.sources.count == 2 && session.cinema.scanningSourceIDs.isEmpty })
                await sources.layOut()
                sources.expectInSight([FL("添加文件夹…"), FL("全部扫描"), FL("完成")])
                #expect(sources.scrolls() == [false, false])
                sources.panel?.close()
                #expect(await until { sources.hasEnded && FlayerDialog.frontDialogWindow == nil })
            }
        }
    }
}
