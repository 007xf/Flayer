import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// 0.8.0 ui-settings, group 3: ⌘1 and the header control of the cinema take one path, and the match dialog advises only a step it offers.
/// In-memory fixtures; offscreen windows never order front or open a file, service or account.
@Suite("Settings073 group 3: cinema command and match dialogs", .serialized)
@MainActor struct Settings073Group3Tests {
    @MainActor private struct Rig {
        let folder: URL
        let session: FlayerSession
        let preferences: FlayerPreferencesStore

        init() throws {
            folder = try ArtworkTestSupport.scratchFolder("settings073-3")
            let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
            let player = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
            session = FlayerSession(controller: player)
            preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"),
                                                 mediaServerTokens: MemoryMediaServerTokenStore())
            preferences.value.persistHistory = false
            preferences.value.vodEnabled = true
            preferences.value.cinemaEnabled = true
            session.attachedPreferences = preferences
            session.ui.navigation.select(.cinema)
        }

        /// The service over two invented titles, as the page builds it.
        func cinema() async throws -> CinemaService {
            let library = session.controller.library
            let store = try CinemaStore(path: library.databaseURL.path, artworkDirectories: library.artworkDirectories)
            try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: "fixture-movie", title: "时轨之门", isFilm: true))) // l10n-ignore
            try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: "fixture-series", title: "星环战记", isFilm: false))) // l10n-ignore
            let posters = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
            let artwork = CinemaArtworkService(posters: posters, allowsOnlineEnrichment: { false }, isPassive: true,
                                               artworkDirectories: library.artworkDirectories, remoteFetcher: { _ in nil })
            let preferences = preferences
            let cinema = CinemaService(library: library, store: store, volumeMonitor: CinemaVolumeMonitor(notificationCenter: NotificationCenter()),
                                       artwork: artwork, preferencesProvider: { preferences }, drivesProvider: { RemoteDriveRegistry() },
                                       mountedSharesProvider: { [] })
            session.cinemaStorage = cinema
            await cinema.refresh().value
            try #require(cinema.shelves.contains { $0.kind == .movies })
            session.cinemaPage.hasLoadedOnce = true
            return cinema
        }

        var live: CinemaPageLive {
            CinemaPageLive(session: session, layout: HomeLayout.frame(windowWidth: 920, sidebarHidden: true), scrolled: { _ in })
        }

        func close() {
            session.cinemaStorage?.stop()
            session.controller.library.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// The menu bar of the app for the session, and the item of a gate in it.
    private func menuItem(_ id: FlayerMenuItemID, _ builder: FlayerMenuBuilder, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if builder.gate(of: item) == id { return item }
            if let submenu = item.submenu, let found = menuItem(id, builder, in: submenu) { return found }
        }
        return nil
    }

    /// Chooses the item as AppKit does for a click or its shortcut.
    private func choose(_ item: NSMenuItem) throws {
        let menu = try #require(item.menu)
        menu.performActionForItem(at: menu.index(of: item))
    }

    /// What the header's control of the live page selects now.
    private func headerSelection(_ rig: Rig, _ cinema: CinemaService) -> CinemaDisplayMode {
        let data = CinemaPageData.make(rig.live.input(cinema, page: rig.session.cinemaPage))
        return CinemaPageBody(data: data, layout: rig.live.layout, draft: .constant(""), searchExpanded: .constant(false),
                              artwork: CinemaArtwork(), actions: CinemaPageActions()).modeSelection.wrappedValue
    }

    private func expectTicks(_ mode: CinemaDisplayMode, _ builder: FlayerMenuBuilder, _ menu: NSMenu, _ rig: Rig,
                             _ label: String) throws {
        builder.apply(builder.gateInput(for: rig.session), to: menu)
        let shelves = try #require(menuItem(.layoutFirst, builder, in: menu))
        let wall = try #require(menuItem(.layoutSecond, builder, in: menu))
        #expect(shelves.state == (mode == .shelves ? .on : .off), "\(label)")
        #expect(wall.state == (mode == .posterWall ? .on : .off), "\(label)")
    }

    @Test func theShelvesCommandLeavesAFilterASearchWordAndAnOpenedShelf() async throws {
        let rig = try Rig()
        defer { rig.close() }
        try await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            let cinema = try await rig.cinema()
            let page = rig.session.cinemaPage
            let builder = FlayerMenuBuilder(session: rig.session)
            let menu = builder.mainMenu(registeringIn: nil)
            let command = try #require(menuItem(.layoutFirst, builder, in: menu))
            let actions = rig.live.actions(cinema, page: page)
            let cases: [(String, () -> Void)] = [
                ("filter", { actions.setCategory(.movie) }),
                ("search word", { cinema.filter.query = "时轨" }), // l10n-ignore
                ("opened shelf", { actions.jump(.category(.movie)) }),
                ("show all of the recently added", { actions.jump(.recentlyAdded) }),
            ]
            for (label, enter) in cases {
                enter()
                try #require(cinema.displayMode == .shelves)
                try #require(headerSelection(rig, cinema) == .posterWall, "\(label)")
                try expectTicks(.posterWall, builder, menu, rig, label)

                try choose(command)

                #expect(!CinemaFilterState(of: cinema).hasChanges, "\(label)")
                #expect(page.openedShelf == nil && !page.showsGridForJump, "\(label)")
                #expect(!CinemaPageData.make(rig.live.input(cinema, page: page)).showsGrid, "\(label)")
                #expect(headerSelection(rig, cinema) == .shelves, "\(label)")
                try expectTicks(.shelves, builder, menu, rig, label)
            }
        }
    }

    @Test func theTickIsTheHeadersSelectionForEitherPreferenceWithAndWithoutAFilter() async throws {
        let rig = try Rig()
        defer { rig.close() }
        try await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            let cinema = try await rig.cinema()
            let builder = FlayerMenuBuilder(session: rig.session)
            let menu = builder.mainMenu(registeringIn: nil)
            for preference: CinemaDisplayMode in [.shelves, .posterWall] {
                for filtered in [false, true] {
                    cinema.displayMode = preference
                    cinema.filter.category = filtered ? .movie : nil
                    let selected = headerSelection(rig, cinema)
                    #expect(selected == (preference == .shelves && !filtered ? .shelves : .posterWall))
                    try expectTicks(selected, builder, menu, rig, "\(preference.rawValue), filtered \(filtered)")
                }
            }
            // The wall command stays: it only sets the mode, the filter is kept.
            cinema.displayMode = .shelves
            cinema.filter.category = .movie
            try choose(try #require(menuItem(.layoutSecond, builder, in: menu)))
            #expect(cinema.displayMode == .posterWall && cinema.filter.category == .movie)
            // Browsing full screen has no header control: ⌘1 leaves the filter alone and the wall stays ticked.
            cinema.displayMode = .shelves
            rig.session.onWindowCommand = { _ in }
            rig.session.toggleCinemaFullBrowse()
            try choose(try #require(menuItem(.layoutFirst, builder, in: menu)))
            #expect(cinema.filter.category == .movie)
            try expectTicks(.posterWall, builder, menu, rig, "full browse")
        }
    }

    @Test func askingForTheTickNeverBuildsTheServiceAndTheDriveBrowserKeepsItsTwoItems() throws {
        let rig = try Rig()
        defer { rig.close() }
        try FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            let builder = FlayerMenuBuilder(session: rig.session)
            let menu = builder.mainMenu(registeringIn: nil)
            let first = try #require(menuItem(.layoutFirst, builder, in: menu))
            let second = try #require(menuItem(.layoutSecond, builder, in: menu))
            try expectTicks(.shelves, builder, menu, rig, "not loaded")
            try choose(first)
            #expect(!rig.session.hasCinemaLoaded)

            rig.session.ui.overlay = .nasBrowser
            rig.preferences.value.driveBrowserLayout = .list
            try choose(first)
            #expect(rig.preferences.value.driveBrowserLayout == .grid)
            builder.apply(builder.gateInput(for: rig.session), to: menu)
            #expect(first.title == FL("以网格显示") && first.state == .on && second.state == .off)
            try choose(second)
            #expect(rig.preferences.value.driveBrowserLayout == .list)
            #expect(!rig.session.hasCinemaLoaded)
        }
    }

    // MARK: A word that is not committed yet

    @Test func theShelvesCommandEmptiesAWordThatWasJustTyped() async throws {
        let rig = try Rig()
        defer { rig.close() }
        try await FlayerPreferencesStore.$scopedStore.withValue(rig.preferences) {
            let cinema = try await rig.cinema()
            let builder = FlayerMenuBuilder(session: rig.session)
            let menu = builder.mainMenu(registeringIn: nil)
            let command = try #require(menuItem(.layoutFirst, builder, in: menu))
            rig.session.cinemaPage.searchExpanded = true
            let width: CGFloat = 1400
            let root = CinemaPageLive(session: rig.session, layout: HomeLayout.frame(windowWidth: width, sidebarHidden: true), scrolled: { _ in })
                .frame(width: width, height: 800).environment(\.flayerTextScale, 1)
            let host = NSHostingView(rootView: root)
            host.frame = CGRect(x: 0, y: 0, width: width, height: 800)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            rig.session.window = window
            defer { window.contentView = nil; window.close() }
            func turn(_ milliseconds: Int) async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(milliseconds))
                host.layoutSubtreeIfNeeded()
            }
            func field(_ view: NSView) -> NSTextField? {
                if let text = view as? NSTextField, text.isEditable { return text }
                return view.subviews.lazy.compactMap(field).first
            }
            try await turn(100)
            for composing in [false, true] {
                let input = try #require(field(host), "no search field")
                try #require(window.makeFirstResponder(input))
                let editor = try #require(input.currentEditor() as? NSTextView)
                editor.selectAll(nil)
                if composing {
                    editor.setMarkedText("shigui", selectedRange: NSRange(location: 6, length: 0), replacementRange: editor.selectedRange())
                    try await turn(400)
                    try #require(editor.hasMarkedText())
                } else {
                    editor.insertText("时轨", replacementRange: editor.selectedRange()) // l10n-ignore
                }
                try #require(!input.stringValue.isEmpty && cinema.filter.query.isEmpty, "composing \(composing): \(input.stringValue)")
                builder.apply(builder.gateInput(for: rig.session), to: menu)
                try choose(command)
                try await turn(500)
                let shown = try #require(field(host))
                #expect(shown.stringValue.isEmpty, "composing \(composing): the field still holds \(shown.stringValue)")
                #expect((shown.currentEditor() as? NSTextView)?.hasMarkedText() != true, "composing \(composing): still composing")
                #expect(cinema.filter.query.isEmpty, "composing \(composing): the word came back as \(cinema.filter.query)")
                #expect(headerSelection(rig, cinema) == .shelves, "composing \(composing)")
            }
        }
    }

    // MARK: Match dialog

    private func model(_ phase: HomeMatchModel.Phase) -> HomeMatchModel {
        HomeMatchModel(title: "晴空物语", year: nil, kind: .film, phase: phase, // l10n-ignore
                       backend: .init(search: { _, _, _ in .init(state: .searched, candidates: [], failedServices: []) },
                                      poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: {},
                                      awaitsPosterAnswer: { false }))
    }

    /// The empty block the hosted dialog composes (offscreen AppKit offers no text to read back).
    private func notice(in value: Any, depth: Int = 0) -> FlayerEmptyState? {
        guard depth < 32 else { return nil }
        if let note = value as? FlayerEmptyState { return note }
        let shape = Mirror(reflecting: value)
        switch shape.displayStyle {
        case .struct?, .tuple?, .enum?, .optional?:
            for child in shape.children {
                if let note = notice(in: child.value, depth: depth + 1) { return note }
            }
        default: break
        }
        return nil
    }

    /// The dialog in an offscreen window; answers its empty block and whether the 选择图片… button was laid out.
    private func hosted(_ dialog: HomeMatchDialog) throws -> (note: FlayerEmptyState, offersPicture: Bool) {
        _ = NSApplication.shared
        var seen: [String: CGRect] = [:]
        let root = dialog.environment(\.flayerLayoutProbe) { seen[$0] = $1 }
            .frame(width: HomeMatchDialog.width, height: 780).coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerTextScale, 1)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: HomeMatchDialog.width, height: 780)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        try #require(!seen.isEmpty)
        return (try #require(notice(in: dialog.body)), seen["flayer.pill.label." + FL("选择图片…")] != nil)
    }

    @Test func theMatchDialogAdvisesALocalPictureOnlyWhereItOffersOne() throws {
        let bare = try hosted(HomeMatchDialog(model: model(.failed), autoSearch: false) { _ in })
        #expect(bare.note.title == FL("暂时无法连接海报服务") && bare.note.message == FL("稍后再试。") && !bare.offersPicture)
        let offering = try hosted(HomeMatchDialog(model: model(.failed), autoSearch: false, chooseImage: {}) { _ in })
        #expect(offering.note.message == FL("稍后再试，或者先选一张本地图片。") && offering.offersPicture)

        let none = try hosted(HomeMatchDialog(model: model(.noServices), autoSearch: false) { _ in })
        #expect(none.note.title == FL("这个类型暂时没有可用的海报服务") && none.note.message == nil && !none.offersPicture)
        let local = try hosted(HomeMatchDialog(model: model(.noServices), autoSearch: false, chooseImage: {}) { _ in })
        #expect(local.note.message == FL("可以在访达里选一张本地图片作为海报。") && local.offersPicture)
    }
}
