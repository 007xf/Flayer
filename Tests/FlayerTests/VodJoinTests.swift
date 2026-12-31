import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// One source on no network. Every search is answered with forty films of the name that was asked for, one a year; the detail of each has
/// ninety episodes, so that the detail is longer than the window.
private final class VodJoinSource: URLProtocol, @unchecked Sendable {
    static let years = Array((1987...2026).reversed())
    /// While this is on, the second source keeps everybody waiting (ten seconds at most). It never has a film.
    static let holdsSlowSource = OSAllocatedUnfairLock(initialState: false)
    /// What a search finds: forty films; the newest alone; that one without its year, which only its detail says.
    enum Found { case all, one, oneUndated }
    static let found = OSAllocatedUnfairLock(initialState: Found.all)
    private struct Late: @unchecked Sendable { let request: VodJoinSource; let left: Int }

    private static func answerLate(_ late: Late) {
        guard late.left > 0, holdsSlowSource.withLock({ $0 }) else { return late.request.answer([]) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { answerLate(Late(request: late.request, left: late.left - 1)) }
    }

    private func answer(_ rows: [[String: Any]]) {
        guard let url = request.url, let answer = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: ["code": 1, "page": 1, "pagecount": 1, "limit": 40, "total": rows.count, "list": rows]) else { return }
        client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private static let asked = OSAllocatedUnfairLock(initialState: "")

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VodJoinSource.self]
        configuration.urlCache = nil
        return configuration
    }

    private static func row(_ name: String, _ year: Int) -> [String: Any] {
        ["vod_id": String(year), "vod_name": name, "vod_year": year, "vod_play_from": "main",
         "vod_play_url": (1...90).map { "E\($0)$https://fixture.invalid/\($0).mp4" }.joined(separator: "#")]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.url?.host == "slow.invalid" { return Self.answerLate(Late(request: self, left: 500)) }
        guard let url = request.url, url.host == "fixture.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        var type = "application/json", data = Data(repeating: 0x47, count: 376)
        if url.pathExtension == "mp4" {
            type = "video/mp4"
        } else {
            let rows: [[String: Any]]
            if let id = value("ids"), let year = Int(id) {
                rows = [Self.row(Self.asked.withLock { $0 }, year)]
            } else {
                let name = value("wd") ?? ""
                Self.asked.withLock { $0 = name }
                let found = Self.found.withLock { $0 }
                rows = Self.years.prefix(found == .all ? Self.years.count : 1).map { year in
                    var row = Self.row(name, year)
                    if found == .oneUndated { row["vod_year"] = nil }
                    return row
                }
            }
            data = (try? JSONSerialization.data(withJSONObject: ["code": 1, "page": 1, "pagecount": 1, "limit": 40, "total": rows.count, "list": rows])) ?? Data()
        }
        guard let answer = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type]) else { return }
        client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// The charts: twenty-four films on every day of the week, `day * 100` and on, and three popular ones.
private actor VodJoinCharts: ArtworkTransport {
    static let name = "晴空物语" // l10n-ignore
    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        func film(_ id: Int) -> [String: Any] { ["id": id, "name": "Film \(id)", "name_cn": "\(Self.name) \(id)", "type": 2, "air_date": "2026-01-04", "date": "2026-01-04"] }
        let answer: Any = request.url.path == "/calendar"
            ? (1...7).map { day in ["weekday": ["id": day], "items": (0..<24).map { film(day * 100 + $0) }] as [String: Any] }
            : ["data": (1...3).map(film)]
        return .init(status: 200, body: try JSONSerialization.data(withJSONObject: answer))
    }
}

/// 影视 in the window as it is put together: the real `HomeView` with its one top row, the real section, a real store on canned answers, and
/// the key monitor of the window.
@Suite("VOD in the window", .serialized)
@MainActor struct VodJoinTests {
    private static let first = "时轨之门", second = "星环战记" // l10n-ignore

    @MainActor private final class Room {
        let session: FlayerSession
        let stage: RoomPageStage
        let controller: FlayerWindowController

        init(_ session: FlayerSession, controller: FlayerWindowController, width: CGFloat, reduceMotion: Bool = true) async {
            self.session = session
            self.controller = controller
            let size = CGSize(width: width, height: 760)
            stage = await RoomPageStage(HomeView(session: session)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: reduceMotion))
                .environment(\.roomFrame, RoomLayout.frame(windowSize: size)).environment(\.roomStage, session.ui.stage)
                .environment(\.roomCover, session.ui.roomCover), size: size)
        }

        /// The key goes the way it goes in the app: to the window's monitor first. True: the window took it.
        @discardableResult func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: stage.window.windowNumber, context: nil, characters: characters,
                                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            // As the passive monitor of the window does: whether an input method is composing is asked of the event under way.
            FlayerInputOwnership.observe(event, keyWindow: stage.window)
            var left: NSEvent?
            try RoomPageStage.asCurrentEvent(event) {
                left = controller.handleMonitored(event, in: stage.window)
                if let left { stage.window.sendEvent(left) }
            }
            await stage.settle()
            return left == nil
        }
        func escape() async throws -> Bool { try await key("\u{1b}", code: 53) }

        func word(_ mode: VodPageMode) -> String { "roomWords." + VodModeWords.title(mode, charts: true) }

        /// To the charts, and one of them open as a wall.
        func openWall() async throws {
            #expect(await stage.until { stage.frames["vod.chart.shelf.\(VodChartKind.calendar)"] != nil })
            let shelf = try #require(stage.frames["vod.chart.shelf.\(VodChartKind.calendar)"])
            try await stage.click(at: CGPoint(x: shelf.minX + 20, y: shelf.minY + 12))
            #expect(await stage.until { session.closeVodWall != nil && stage.frames["vod.chart.wall.title"] != nil }, "the wall is open")
        }

        /// What is longer than the window and runs up and down: the page, and over it the detail.
        func scrollers() -> [NSScrollView] {
            func all(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(all) }
            return all(stage.host).filter { $0.frame.width > 300 && ($0.documentView?.frame.height ?? 0) > $0.contentSize.height + 100 }
        }

        /// `under`: what was there before the detail.
        func scroller(besides under: [NSScrollView] = []) throws -> NSScrollView {
            try #require(scrollers().last { scroll in !under.contains { $0 === scroll } }, "nothing scrolls")
        }

        /// Scrolls what lies on top: the detail where one is open, else the page.
        func scroll(to offset: CGFloat, besides under: [NSScrollView] = []) async throws {
            let scroll = try scroller(besides: under)
            for step in 1...8 {
                scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: offset * CGFloat(step) / 8))
                scroll.reflectScrolledClipView(scroll.contentView)
                await stage.settle()
            }
            #expect(scroll.contentView.bounds.minY > offset / 2, "it did scroll")
        }

        func search(_ text: String) async throws {
            session.ui.vodPageMode = .search
            session.vod.query = text
            await session.vod.search(text).value
            #expect(await stage.until { stage.frames["vod.results.title"] != nil && !session.vod.results.isEmpty })
        }

        func closeDialog(_ entry: String) async throws {
            for _ in 0..<200 where FlayerDialog.frontDialogWindow == nil { try? await Task.sleep(for: .milliseconds(10)); await stage.settle(1) }
            let panel = try #require(FlayerDialog.frontDialogWindow, "\(entry): a dialog opens")
            panel.close()
            for _ in 0..<200 where FlayerDialog.frontDialogWindow != nil { try? await Task.sleep(for: .milliseconds(10)); await stage.settle(1) }
            #expect(FlayerDialog.frontDialogWindow == nil)
        }
    }

    private func withRoom(_ label: String, width: CGFloat = 1180, charts: Bool = true, reduceMotion: Bool = true, prepare: (FlayerSession) throws -> Void = { _ in },
                          _ body: @MainActor (Room) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: label); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.vodSources = [try VodSource(address: "https://fixture.invalid")]
        prefs.value.vodSupply.options.animeOnlyCharts = true
        for feature in [VodFeature.seriesSubscriptions, .categoryBrowse, .creatorSubscriptions, .panSou] { try prefs.setVodFeature(feature, enabled: true) }
        try prefs.setVodFeature(.homeRankings, enabled: charts)
        let defaults = FlayerInMemoryDefaults()
        let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false),
                                              library: rig.library, commandDefaults: defaults)
        coordinator.scriptedEngineOpen = { _, _ in throw URLError(.cancelled) }
        let session = FlayerSession(controller: coordinator)
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        prefs.attach(to: session)
        session.vodCMSClient = VodCMSClient(configuration: { _ in VodJoinSource.configuration() })
        session.vodLineProbe = VodProbe(configuration: { _ in VodJoinSource.configuration() })
        // Neither the keychain nor the network is asked.
        session.vodPanSou = VodPanSouConnection(preferences: { prefs }, vault: PanSaveVault(), transport: PanSaveTransport())
        FlayerPreferencesStore.setProcessWideStore(prefs)
        defer { FlayerPreferencesStore.setProcessWideStore(nil) }
        let outcome: Result<Void, any Error>
        do {
            try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                await session.home.model.refreshAndWait()
                session.vod.automaticMaintenance = false
                session.vod.chartQueue = ArtworkRequestQueue(transport: VodJoinCharts(), clock: FakeArtworkClock(), minimumInterval: 0)
                try session.vod.discovery.setEnabled(.subscriptions, true)
                try prepare(session)
                // Only the key monitor of the real window takes part: the page on screen is the one of the stage.
                let controller = FlayerWindowController(session: session)
                controller.window?.contentView = NSView()
                session.window = nil
                session.ui.navigation.select(.vod)
                let room = await Room(session, controller: controller, width: width, reduceMotion: reduceMotion)
                defer { room.stage.close() }
                try await body(room)
                session.vod.closeDetail()
                try? session.vod.discovery.setEnabled(.subscriptions, false)
                session.vod.itemStore.close()
            }
            outcome = .success(())
        } catch { outcome = .failure(error) }
        await coordinator.shutdown()
        try outcome.get()
    }

    // MARK: The field in the window's row

    @Test(arguments: [CGFloat(1180), 700]) func theFieldOfTheRowTakesTheKeyboardAndSearches(width: CGFloat) async throws {
        try await withRoom("vod-join-field", width: width, charts: false) { room in
            let stage = room.stage, session = room.session
            #expect(await stage.until { stage.window.firstResponder is NSTextView }, "nothing to look at: the page is entered with the keyboard in the field")
            let field = try #require(stage.frames["vod.search"]), sources = try #require(stage.frames["vod.bar.sources"])
            #expect(field.maxY < RoomMetrics.pageTop && abs(field.midY - sources.midY) <= 1 && field.maxX <= sources.minX, "\(field) \(sources)")
            #expect(stage.frames["home.top.field"] == nil && stage.frames["home.top.searchIcon"] == nil, "the only field and the only magnifier")
            func fields(_ view: NSView) -> [NSTextField] { ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields) }
            #expect(fields(stage.host).count == 1, "the page draws none of its own")
            let editor = try #require(stage.window.firstResponder as? NSTextView)
            editor.insertText(Self.first, replacementRange: NSRange(location: NSNotFound, length: 0))
            await stage.settle()
            #expect(session.vod.query == Self.first)
            // A Return that confirms a candidate of an input method is not a search.
            editor.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(try await !room.escape(), "the window leaves the key to the input method")
            #expect(session.vod.query.hasPrefix(Self.first), "and the field is not cleared")
            editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            editor.unmarkText()
            session.vod.query = Self.first
            await stage.settle()
            try await room.key("\r", code: 36)
            #expect(await stage.until { stage.frames["vod.results.title"] != nil && !session.vod.results.isEmpty })
            #expect(session.vod.lastSubmittedQuery == Self.first && stage.window.firstResponder is NSTextView, "the field keeps the keyboard")
            // ⌘F from elsewhere on the page.
            stage.window.makeFirstResponder(nil)
            await stage.settle()
            session.presentQuickSearch()
            #expect(await stage.until { stage.window.firstResponder is NSTextView }, "⌘F")
            #expect(session.ui.overlay == .none)
            _ = try await room.escape()
            #expect(session.vod.query.isEmpty, "Escape clears it")
        }
    }

    // MARK: The ground

    /// 影视 is left and entered by the rows of the sidebar: from a wall, from the charts, and with a title open.
    @Test func thePageThatIsLeftNoLongerChangesTheFocus() async throws {
        try await withRoom("vod-join-left") { room in
            let stage = room.stage, session = room.session, ground = session.ui.stage
            @MainActor func go(to next: HomePage, _ focus: RoomFocus, _ what: String) async throws {
                await stage.settle(20)
                let old = stage.host.pageScrollers, from = session.ui.navigation.pageBehindSettings
                try #require(!old.isEmpty, "\(what): there is a page to leave")
                var said: [RoomFocus] = []
                ground.onFocus = { said.append($0) }
                defer { ground.onFocus = nil }
                try await stage.click(next.sidebarRow)
                try #require(session.ui.navigation.route == HomeRoute.root(of: next))
                try #require(await stage.until { old.allSatisfy { $0.window == nil } }, "\(what): the old page is gone")
                #expect(ground.focus == focus, "\(what), \(from) to \(next): \(said)")
            }
            @MainActor func round(_ what: String, _ focus: RoomFocus) async throws {
                #expect(await stage.until { ground.focus == focus }, "\(what): \(ground.focus)")
                try await go(to: .recents, .soft, what)
                try await go(to: .vod, focus, what)
                try await go(to: .home, .clear, what)
                try await go(to: .vod, focus, what)
            }
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil })
            try await round("the charts", .clear)
            try await room.search(Self.second)
            try await round("the results", .soft)
            await session.vod.openDetail(for: session.vod.results[5], autoProbe: false).value
            try await round("a title", .clear)
        }
    }

    @Test func theGroundIsThePagesOwnAgainWhenTheDetailCloses() async throws {
        try await withRoom("vod-join-ground", prepare: { _ = try $0.vod.discovery.subscribe(title: Self.first, year: 2026) }) { room in
            let stage = room.stage, session = room.session, ground = session.ui.stage
            // A title with episodes, whose detail is longer than the window.
            try await room.search(Self.second)
            let title = session.vod.results[5]
            try await stage.click(room.word(.search))
            @MainActor func openAndClose(_ page: String, _ focus: RoomFocus) async throws {
                await stage.settle(20)
                #expect(await stage.until { ground.focus == focus }, "\(page): \(ground.focus)")
                let film = ground.subject, under = room.scrollers()
                await session.vod.openDetail(for: title, autoProbe: false).value
                #expect(await stage.until { ground.focus == .clear && ground.subject != film }, "\(page): the detail is about its own film, not \(ground.focus) \(ground.subject.id), was \(film.id)")
                try await Task.sleep(for: .milliseconds(300))
                await stage.settle()
                #expect(ground.focus == .clear, "\(page): the page underneath keeps out of it")
                // The page's own words scroll away and the ground goes out of focus with them.
                try await room.scroll(to: 400, besides: under)
                #expect(await stage.until { ground.focus == .soft }, "\(page): the detail has scrolled")
                session.vod.closeDetail()
                #expect(await stage.until { ground.focus == focus && ground.subject == film }, "\(page): \(ground.focus), \(ground.subject.id), was \(film.id)")
                // Opened again while the layer still fades out: it is the detail's ground once more, at the head of the page.
                await session.vod.openDetail(for: title, autoProbe: false).value
                #expect(await stage.until { ground.focus == .clear && ground.subject != film }, "\(page): again, \(ground.focus) \(ground.subject.id)")
                try await Task.sleep(for: .milliseconds(500))
                await stage.settle()
                #expect(ground.focus == .clear && ground.subject != film, "\(page): again, and it stays")
                session.vod.closeDetail()
                #expect(await stage.until { ground.focus == focus && ground.subject == film }, "\(page): closed again")
            }
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil && ground.subject != .empty })
            try await openAndClose("charts", .clear)
            // The same name again: the source answers for the detail with the name that was searched for last.
            try await room.search(Self.second)
            try await openAndClose("results", .soft)
            session.ui.vodPageMode = .follow
            #expect(await stage.until { stage.frames.keys.contains { $0.hasPrefix("vod.follow.row.") } })
            try await openAndClose("follow", .list)
        }
    }

    // MARK: The source manager

    @Test func everyEntryOpensTheOneSourceManager() async throws {
        try await withRoom("vod-join-sources", prepare: { _ = try $0.vod.discovery.subscribe(title: Self.first, year: 2026) }) { room in
            let stage = room.stage, session = room.session
            #expect(await stage.until { stage.frames["vod.bar.sources"] != nil })
            try await stage.click("vod.bar.sources")
            try await room.closeDialog("the row")
            try await Task.sleep(for: .milliseconds(300))
            // Again after it has closed.
            try await stage.click("vod.bar.sources")
            try await room.closeDialog("the row, again")
            try await Task.sleep(for: .milliseconds(300))
            // The list of 追更 offers it while no source is there.
            session.attachedPreferences?.value.vodSources = []
            session.ui.vodPageMode = .follow
            let button = "flayer.notice." + FL("管理源")
            #expect(await stage.until { stage.frames[button] != nil })
            try await stage.click(button)
            try await room.closeDialog("the list")
        }
    }

    // MARK: Into the detail and back

    /// Follows the title and asks for the shares of the net disks, as a person would.
    private func useDetail(_ room: Room, _ from: String) async throws {
        let stage = room.stage, session = room.session
        #expect(await stage.until { session.vod.selectedTitle != nil && stage.frames["vod.detail.follow"] != nil }, "\(from): the detail is open")
        let title = try #require(session.vod.selectedTitle)
        func followed() -> Bool { ((try? session.vod.discovery.list()) ?? []).contains { VodFollowRules.record(for: title, in: [$0]) != nil } }
        if !followed() {
            try await stage.click("vod.detail.follow")
            #expect(await stage.until { followed() }, "\(from): 追更 does it")
        }
        let tab = "roomWords." + FL("网盘资源")
        #expect(await stage.until { stage.frames[tab] != nil }, "\(from): \(stage.frames.keys.filter { $0.hasPrefix("roomWords") })")
        try await room.scroll(to: 260)
        try await stage.click(tab)
        #expect(session.vod.selectedTitle?.id == title.id, "\(from): and the detail stays open")
    }

    @Test func theWayBackFromTheDetailLeadsToTheCardOrTheLineThatOpenedIt() async throws {
        try await withRoom("vod-join-back", prepare: { _ = try $0.vod.discovery.subscribe(title: Self.first, year: 2026) }) { room in
            let stage = room.stage, session = room.session
            // From the results of a search.
            try await room.search(Self.second)
            let charts = try #require(stage.frames[room.word(.search)])
            try await room.scroll(to: 400)
            let left = try room.scroller().contentView.bounds.minY
            let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760)), card = CGPoint(x: frame.contentX + frame.margin + 60, y: 400)
            // A place is told once: what is asked for from here on belongs to the page that comes.
            stage.forget()
            try await stage.click(at: card)
            try await useDetail(room, "results")
            #expect(try await room.escape())
            #expect(await stage.until { session.vod.selectedTitle == nil })
            try await Task.sleep(for: .milliseconds(400))
            await stage.settle(20)
            #expect(session.ui.vodPageMode == .search && session.vod.lastSubmittedQuery == Self.second)
            let back = try room.scroller().contentView.bounds.minY
            #expect(abs(back - left) <= 2, "the results stand at \(back), left at \(left)")

            // From a chart: its film is searched for, a result opens the detail, and the way back leads there.
            let page = try room.scroller()
            page.contentView.scroll(to: .zero)
            page.reflectScrolledClipView(page.contentView)
            await stage.settle(20)
            stage.forget()
            try await stage.click(at: CGPoint(x: charts.midX, y: charts.midY))
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil })
            try await stage.click("vod.hero.search")
            #expect(await stage.until { session.vod.lastSubmittedQuery.hasPrefix(VodJoinCharts.name) && !session.vod.results.isEmpty && stage.frames["vod.results.title"] != nil })
            let query = session.vod.lastSubmittedQuery
            await stage.settle(20)
            #expect(try room.scroller().contentView.bounds.minY <= 1, "a new search begins at its head")
            stage.forget()
            try await stage.click(at: card)
            try await useDetail(room, "chart")
            #expect(try await room.escape())
            #expect(await stage.until { session.vod.selectedTitle == nil && session.vod.lastSubmittedQuery == query && session.ui.vodPageMode == .search })

            // From a line of 追更.
            session.ui.vodPageMode = .follow
            let record = try #require(try session.vod.discovery.list().first { $0.title == Self.first })
            #expect(await stage.until { stage.frames["vod.follow.row.\(record.id)"] != nil })
            await stage.settle(20)
            let line = try #require(stage.frames["vod.follow.row.\(record.id)"])
            stage.forget()
            try await stage.click(at: CGPoint(x: line.minX + 60, y: line.midY))
            try await useDetail(room, "follow")
            #expect(try await room.escape())
            #expect(await stage.until { session.vod.selectedTitle == nil && session.ui.vodPageMode == .follow }, "back to 追更, not to the search it went through")
            #expect(await stage.until { VodFollowFocusRequest.current(session).opened == nil })
            try await Task.sleep(for: .milliseconds(400))
            await stage.settle(20)
            try await stage.press("\r", code: 36)
            #expect(await stage.until { session.vod.selectedTitle?.title == Self.first }, "the keyboard is on the line that opened it")
        }
    }

    /// Two sources, of which one is slow: the results of the other are there while the run of the pressed line still waits.
    private func withSlowSource(_ label: String, year: Int, _ body: @MainActor (Room, VodFollowRecord) async throws -> Void) async throws {
        VodJoinSource.holdsSlowSource.withLock { $0 = true }
        defer { VodJoinSource.holdsSlowSource.withLock { $0 = false } }
        try await withRoom(label, prepare: { session in
            session.attachedPreferences?.value.vodSources.append(try VodSource(address: "https://slow.invalid"))
            try session.attachedPreferences?.setVodFeature(.streamSearch, enabled: true)
            _ = try session.vod.discovery.subscribe(title: Self.first, year: year)
        }) { room in try await body(room, try #require(try room.session.vod.discovery.list().first)) }
    }

    private func press(_ record: VodFollowRecord, in room: Room) async throws {
        // A list that is still fading out would come back without saying anew where its lines are.
        try await Task.sleep(for: .milliseconds(400))
        await room.stage.settle()
        room.session.ui.vodPageMode = .follow
        room.stage.forget()
        #expect(await room.stage.until { room.stage.frames["vod.follow.row.\(record.id)"] != nil })
        await room.stage.settle(20)
        let line = try #require(room.stage.frames["vod.follow.row.\(record.id)"])
        try await room.stage.click(at: CGPoint(x: line.minX + 60, y: line.midY))
        #expect(await room.stage.until { room.session.ui.vodPageMode == .search && room.session.vod.lastSubmittedQuery == record.title })
    }

    private func closeDetail(_ room: Room) async throws {
        room.session.vod.closeDetail()
        try await Task.sleep(for: .milliseconds(400))
        await room.stage.settle(20)
    }

    /// The run of the line comes to nothing, and what the person opened meanwhile is not its detail.
    @Test func aDetailThatThePersonOpenedDoesNotLeadToTheFollowedLine() async throws {
        try await withSlowSource("vod-join-own-detail", year: 1950) { room, record in
            let session = room.session
            try await press(record, in: room)
            #expect(await room.stage.until { !session.vod.results.isEmpty }, "the quick source has answered")
            #expect(session.vod.searchPhase == .searching, "and the slow one has not")
            session.vod.openDetail(for: try #require(session.vod.results.first), autoProbe: false)
            VodJoinSource.holdsSlowSource.withLock { $0 = false }
            #expect(await room.stage.until { session.vod.searchPhase != .searching })
            try await Task.sleep(for: .milliseconds(300))
            try await closeDetail(room)
            #expect(session.ui.vodPageMode == .search, "back at the results it was opened from")
        }
    }

    @Test func aDetailThatGaveWayToAnotherTitleDoesNotLeadToTheFollowedLine() async throws {
        try await withRoom("vod-join-other-detail", prepare: { _ = try $0.vod.discovery.subscribe(title: Self.first, year: 2026) }) { room in
            let session = room.session, record = try #require(try session.vod.discovery.list().first)
            try await press(record, in: room)
            #expect(await room.stage.until { session.vod.selectedTitle?.title == Self.first })
            await session.vod.openDetail(for: VodTitle(id: "m:other", titleKey: "other", title: Self.second, year: 2020, offers: []), autoProbe: false).value
            await room.stage.settle(20)
            #expect(session.vod.selectedTitle?.titleKey == "other")
            try await closeDetail(room)
            #expect(session.ui.vodPageMode == .search)
        }
    }

    private func finding(_ found: VodJoinSource.Found, _ run: () async throws -> Void) async throws {
        VodJoinSource.found.withLock { $0 = found }
        defer { VodJoinSource.found.withLock { $0 = .all } }
        try await run()
    }

    /// The list of a source often leaves the year out. The detail brings it, and the title goes by another key from then on.
    @Test func aTitleWhoseYearIsOnlyInTheDetailLeadsBackToTheFollowedLine() async throws {
        try await finding(.oneUndated) {
            try await withRoom("vod-join-undated", prepare: { _ = try $0.vod.discovery.subscribe(title: Self.first, year: 2026) }) { room in
                let session = room.session, record = try #require(try session.vod.discovery.list().first)
                try await room.search(Self.first)
                let undated = try #require(session.vod.results.first)
                #expect(undated.year == nil)
                try await press(record, in: room)
                #expect(await room.stage.until { session.vod.selectedTitle?.year == 2026 && !session.vod.isLoadingDetail })
                #expect(session.vod.selectedTitle?.titleKey != undated.titleKey, "or this proves nothing")
                try await Task.sleep(for: .milliseconds(300))
                await room.stage.settle(20)
                try await closeDetail(room)
                #expect(session.ui.vodPageMode == .follow)
                try await room.stage.press("\r", code: 36)
                #expect(await room.stage.until { session.vod.selectedTitle?.title == Self.first }, "the keyboard is on the line that opened it")
            }
        }
    }

    /// The followed title is left behind on another page; when the person opens it from the results later on, those are where it leads back to.
    @Test(arguments: [false, true]) func theWayBackToAFollowedLineIsNotKeptForALaterVisit(closedElsewhere: Bool) async throws {
        try await finding(.one) {
            try await withRoom("vod-join-stale", prepare: { _ = try $0.vod.discovery.subscribe(title: Self.first, year: 2026) }) { room in
                let session = room.session, stage = room.stage, record = try #require(try session.vod.discovery.list().first)
                try await press(record, in: room)
                #expect(await stage.until { session.vod.selectedTitle?.title == Self.first && stage.frames["vod.detail.follow"] != nil })
                let own = try #require(session.vod.selectedTitle)
                session.ui.navigation.select(.cinema)
                try await Task.sleep(for: .milliseconds(400))
                await stage.settle(20)
                if closedElsewhere {
                    session.vod.closeDetail()
                } else {
                    await session.vod.openDetail(for: VodTitle(id: "m:other", titleKey: "other", title: Self.second, year: 2020, offers: []), autoProbe: false).value
                }
                await stage.settle(20)
                stage.forget()
                session.ui.navigation.select(.vod)
                if !closedElsewhere {
                    #expect(await stage.until { stage.frames["vod.detail.follow"] != nil })
                    try await closeDetail(room)
                }
                #expect(await stage.until { stage.frames["vod.results.title"] != nil })
                #expect(session.vod.selectedTitle == nil && session.ui.vodPageMode == .search)
                try await Task.sleep(for: .milliseconds(300))
                await stage.settle(20)
                if closedElsewhere {
                    let head = try #require(stage.frames["vod.results.title"])
                    try await stage.click(at: CGPoint(x: head.minX + 60, y: head.maxY + 120))
                } else {
                    session.vod.openDetail(for: try #require(session.vod.results.first), autoProbe: false)
                }
                #expect(await stage.until { session.vod.selectedTitle?.id == own.id }, "the same title")
                await stage.settle(20)
                try await closeDetail(room)
                #expect(session.ui.vodPageMode == .search, "back at the results it was opened from")
            }
        }
    }

    /// The first press is given up when the second one searches again; its end takes nothing from the second.
    @Test func aLinePressedTwiceStillLeadsBackToIt() async throws {
        try await withSlowSource("vod-join-twice", year: 2026) { room, record in
            let session = room.session
            try await press(record, in: room)
            try await press(record, in: room)
            try await Task.sleep(for: .milliseconds(200))
            VodJoinSource.holdsSlowSource.withLock { $0 = false }
            #expect(await room.stage.until { session.vod.selectedTitle?.title == Self.first })
            try await closeDetail(room)
            #expect(session.ui.vodPageMode == .follow)
        }
    }

    @Test func theListOfFollowedSeriesComesBackWhereTheLineWasOpened() async throws {
        try await withRoom("vod-join-offset", prepare: { session in
            for year in 1995...2026 { _ = try session.vod.discovery.subscribe(title: Self.first, year: year) }
        }) { room in
            let stage = room.stage, session = room.session
            session.ui.vodPageMode = .follow
            await stage.settle(20)
            try await room.scroll(to: 500)
            // Left for the search and entered anew: the list begins at its head.
            session.ui.vodPageMode = .search
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil })
            try await Task.sleep(for: .milliseconds(300))
            stage.forget()
            session.ui.vodPageMode = .follow
            #expect(await stage.until { stage.frames.keys.contains { $0.hasPrefix("vod.follow.row.") } })
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle(20)
            #expect(try room.scroller().contentView.bounds.minY <= 1)
            let line = try #require(stage.frames.filter { $0.key.hasPrefix("vod.follow.row.") && $0.value.minY > 200 }.values.min { $0.minY < $1.minY })
            try await stage.click(at: CGPoint(x: line.minX + 60, y: line.midY))
            #expect(await stage.until { session.vod.selectedTitle != nil })
            try await closeDetail(room)
            #expect(session.ui.vodPageMode == .follow)
            #expect(try room.scroller().contentView.bounds.minY <= 60, "not where it stood on the visit before")
        }
    }

    /// Something played from the detail takes the whole page down. What it stood on is still known when it comes back.
    @Test func theGroundIsThePagesOwnAfterThePageWasTakenDownBehindTheDetail() async throws {
        try await withRoom("vod-join-remount") { room in
            let stage = room.stage, session = room.session, ground = session.ui.stage
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil && ground.subject != .empty })
            try await room.search(Self.second)
            await stage.settle(20)
            let film = ground.subject
            await session.vod.openDetail(for: session.vod.results[5], autoProbe: false).value
            #expect(await stage.until { ground.subject != film && ground.focus == .clear })
            let view = stage.host.rootView
            stage.host.rootView = AnyView(Color.clear)
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle()
            stage.host.rootView = view
            #expect(await stage.until { stage.frames["vod.detail.follow"] != nil })
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle(20)
            #expect(session.vod.selectedTitle != nil && ground.subject != film)
            session.vod.closeDetail()
            #expect(await stage.until { ground.subject == film }, "\(ground.subject.id), was \(film.id)")
        }
    }

    /// The settings lie over the detail, and its only source goes there: the detail closes while the page has no ground to give back.
    @Test func theGroundIsThePagesOwnAfterTheDetailClosedBehindTheSettings() async throws {
        try await withRoom("vod-join-settings") { room in
            let stage = room.stage, session = room.session, ground = session.ui.stage
            #expect(await stage.until { stage.frames["vod.hero.search"] != nil && ground.subject != .empty })
            try await room.search(Self.second)
            let title = session.vod.results[5]
            session.ui.vodPageMode = .browse
            try await Task.sleep(for: .milliseconds(400))
            await stage.settle(20)
            let film = ground.subject
            await session.vod.openDetail(for: title, autoProbe: false).value
            #expect(await stage.until { ground.subject != film && ground.focus == .clear })
            session.enterSettings(page: .pane(.playback))
            await stage.settle(20)
            #expect(session.settingsOnScreen)
            session.attachedPreferences?.value.vodSources = []
            #expect(await stage.until { session.vod.selectedTitle == nil })
            try await Task.sleep(for: .milliseconds(400))
            await stage.settle(20)
            session.leaveSettings()
            #expect(await stage.until { ground.subject == film }, "\(ground.subject.id), was \(film.id)")
            try await Task.sleep(for: .milliseconds(300))
            await stage.settle(20)
            #expect(ground.subject == film && session.ui.vodPageMode == .browse, "and it stays")
            // The debt is paid: another detail gives back the page's film as ever.
            #expect(!VodGroundFilm.current(session).isOwed && VodGroundFilm.current(session).film == film)
        }
    }

    // MARK: The sidebar beside a field in use

    @Test(arguments: [false, true]) func theFieldKeepsItsEditorWhenTheSidebarGoesAndComes(reduceMotion: Bool) async throws {
        try await withRoom("vod-join-sidebar", charts: false, reduceMotion: reduceMotion) { room in
            let stage = room.stage, session = room.session
            #expect(await stage.until { stage.window.firstResponder is NSTextView })
            let editor = try #require(stage.window.firstResponder as? NSTextView), field = try #require(editor.delegate as? NSTextField)
            editor.insertText(Self.first, replacementRange: NSRange(location: NSNotFound, length: 0))
            await stage.settle()
            editor.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            let wide = try #require(stage.frames["vod.search"])
            for hidden in [true, false] {
                // A place is told once, when it changes: what is known from here on is said of the row as it is now.
                stage.forget()
                session.toggleSidebar()
                try await Task.sleep(for: .milliseconds(500))
                await stage.settle(20)
                #expect((stage.frames["home.top.selector"] != nil) == hidden, "\(hidden): the narrow row has the menu of the pages, the wide one has not")
                let place = try #require(stage.frames["vod.search"], "\(hidden): the field has moved")
                #expect((abs(place.minX - wide.minX) < 1 && abs(place.width - wide.width) < 1) == !hidden, "\(hidden): \(place), wide \(wide)")
                #expect(stage.window.firstResponder === editor && editor.delegate === field && field.window === stage.window, "\(hidden): the same field")
                #expect(editor.string == Self.first + "x" && editor.hasMarkedText(), "\(hidden): \(editor.string)")
            }
            editor.unmarkText()
        }
    }

    // MARK: The wall of a chart

    /// To another section and back before the wall has faded out: it is the charts again, or a wall that Escape closes.
    @Test func theChartsAreBackWhenTheWallHadNotFadedOutYet() async throws {
        for wait in [0, 60, 120, 200] {
            try await withRoom("vod-join-wall-back", reduceMotion: false) { room in
                let stage = room.stage, session = room.session
                #expect(await stage.until { stage.frames["vod.chart.shelf.\(VodChartKind.calendar)"] != nil })
                @MainActor func height() -> CGFloat { room.scrollers().map { $0.documentView?.frame.height ?? 0 }.max() ?? 0 }
                await stage.settle(20)
                let shelves = height()
                try await room.openWall()
                try await Task.sleep(for: .milliseconds(500)); await stage.settle(20)
                let wall = height()
                try #require(abs(wall - shelves) > 20, "\(wall) \(shelves)")
                session.ui.vodPageMode = .follow
                await stage.settle(2)
                if wait > 0 { try await Task.sleep(for: .milliseconds(wait)); await stage.settle(1) }
                session.ui.vodPageMode = .search
                try await Task.sleep(for: .milliseconds(900)); await stage.settle(20)
                let now = height()
                #expect(abs(now - shelves) < 2 || session.closeVodWall != nil, "after \(wait) ms: \(now), the wall \(wall), the shelves \(shelves)")
            }
        }
    }

    @Test(arguments: [VodPageMode.browse, .follow, .creators]) func anotherSectionLeavesNoWallBehind(_ mode: VodPageMode) async throws {
        try await withRoom("vod-join-wall-\(mode)") { room in
            try await room.openWall()
            try await room.stage.click(room.word(mode))
            #expect(await room.stage.until { room.session.ui.vodPageMode == mode })
            try await expectNoWall(room, "\(mode)")
        }
    }

    @Test(arguments: [false, true]) func aSearchFromTheWallLeavesNoWallBehind(typed: Bool) async throws {
        try await withRoom("vod-join-wall-search") { room in
            let stage = room.stage, session = room.session
            try await room.openWall()
            if typed {
                try await stage.click("vod.search")
                let editor = try #require(stage.window.firstResponder as? NSTextView)
                editor.insertText(Self.first, replacementRange: NSRange(location: NSNotFound, length: 0))
                await stage.settle()
                try await room.key("\r", code: 36)
            } else {
                let card = try #require(stage.frames.filter { $0.key.hasPrefix("vod.chart.card.") && $0.value.minY > 200 && $0.value.minY < 500 }.keys.sorted().first)
                let frame = try #require(stage.frames[card])
                try await stage.click(at: CGPoint(x: frame.midX, y: frame.minY + 30))
            }
            #expect(await stage.until { stage.frames["vod.results.title"] != nil && !session.vod.results.isEmpty })
            stage.window.makeFirstResponder(nil)
            try await expectNoWall(room, typed ? "Return" : "a poster")
        }
    }

    private func expectNoWall(_ room: Room, _ way: String) async throws {
        #expect(await room.stage.until { room.session.closeVodWall == nil }, "\(way): the wall has said that it is closed")
        #expect(try await !room.escape(), "\(way): Escape is not swallowed")
        #expect(try await !room.key("[", code: 33, modifiers: .command), "\(way): nor is ⌘[")
    }

    @Test func escapeClosesTheDrawerBeforeWhatLiesUnderIt() async throws {
        try await withRoom("vod-join-drawer", width: 700) { room in
            let stage = room.stage, session = room.session
            @MainActor func openDrawer() async throws {
                try await stage.click("home.top.selector")
                #expect(await stage.until { session.ui.roomCover.isDrawerOpen })
            }
            try await room.openWall()
            try await openDrawer()
            try await room.key("[", code: 33, modifiers: .command)
            #expect(session.closeVodWall != nil, "⌘[ does nothing to a wall under the drawer")
            #expect(try await room.escape())
            #expect(await stage.until { !session.ui.roomCover.isDrawerOpen })
            #expect(session.closeVodWall != nil, "the drawer first")
            #expect(try await room.escape())
            #expect(await stage.until { session.closeVodWall == nil }, "then the wall")

            await session.vod.openDetail(for: VodTitle(id: "m:open", titleKey: "open", title: Self.second, year: 2020, offers: []), autoProbe: false).value
            #expect(await stage.until { stage.frames["home.top.back"] != nil })
            try await openDrawer()
            try await room.key("[", code: 33, modifiers: .command)
            #expect(session.vod.selectedTitle != nil, "⌘[ does nothing to the detail under the drawer")
            #expect(try await room.escape())
            #expect(await stage.until { !session.ui.roomCover.isDrawerOpen })
            #expect(session.vod.selectedTitle != nil, "the drawer first")
            #expect(try await room.escape())
            #expect(session.vod.selectedTitle == nil, "then the detail")
        }
    }

    // MARK: The day of 今日放送

    /// `NSMenu` waits for a choice; here it takes the item asked for.
    private func choosing(_ pick: @escaping (NSMenu) -> Int?, _ run: () async throws -> Void) async throws {
        let method = try #require(class_getInstanceMethod(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:))))
        let answer: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in
            if let index = pick(menu) { menu.performActionForItem(at: index) }
            return true
        }
        let original = method_setImplementation(method, imp_implementationWithBlock(answer))
        defer { imp_removeBlock(method_setImplementation(method, original)) }
        try await run()
    }

    @Test func inANarrowWindowTheDayIsOneWordAndAnotherDayShowsItsFilms() async throws {
        let calendar = "vod.chart.card.\(VodChartKind.calendar)."
        try await withRoom("vod-join-days", width: 1180) { room in
            #expect(await room.stage.until { room.stage.frames["vod.chart.weekdays"] != nil })
            #expect(room.stage.frames["vod.chart.weekday"] == nil, "seven words have room")
        }
        try await withRoom("vod-join-day", width: 700) { room in
            let stage = room.stage, today = VodDiscoveryCenter.bangumiWeekday(on: Date()), other = today % 7 + 1
            #expect(await stage.until { stage.frames["vod.chart.weekday"] != nil && stage.frames[calendar + "\(today * 100)"] != nil })
            #expect(stage.frames["vod.chart.weekdays"] == nil)
            var titles = [String]()
            try await choosing({ menu in titles = menu.items.map(\.title); return other - 1 }) {
                let word = try #require(stage.frames["vod.chart.weekday"])
                #expect(word.maxX <= 700)
                try await stage.click("vod.chart.weekday")
                #expect(await stage.until { stage.frames[calendar + "\(other * 100)"] != nil }, "the films of the other day")
            }
            #expect(titles == VodChartsRules.weekdayItems(today: today).map(\.title))
        }
    }

    // MARK: A key that is held down

    @Test func aKeyThatIsHeldDownRunsALineOfTheListOnceAndTheArrowsGoOn() async throws {
        let list = VodFollowSamples.list, down = NSEvent.ModifierFlags([.numericPad, .function])
        var opened: [UUID] = [], menus = 0, actions = VodFollowListActions()
        actions.open = { row, _ in opened.append(row.id) }
        let stage = await RoomPageStage(VodFollowListBody(data: list, actions: actions, requestedFocus: .row(list.rows[0].id)), size: CGSize(width: 1100, height: 760))
        defer { stage.close() }
        await stage.settle(20)
        try await choosing({ _ in menus += 1; return nil }) {
            for held in [false, true, true] {
                try await stage.press("\r", code: 36, isRepeat: held)
                try await stage.press(" ", code: 49, isRepeat: held)
            }
        }
        #expect(opened.count == 1 && menus == 1, "\(opened.count) \(menus)")
        let first = opened.first
        for held in [false, true] { try await stage.press("\u{F701}", code: 125, modifiers: down, isRepeat: held) }
        try await stage.press("\r", code: 36)
        #expect(opened.count == 2 && opened.last != first)
        try await stage.press("\u{F700}", code: 126, modifiers: down)
        try await stage.press("\r", code: 36)
        #expect(opened.count == 3 && opened.last != first, "the held arrow went two lines on")
    }

    // MARK: Backspace

    /// The backspace of a keyboard is U+007F, which is not `KeyEquivalent.delete`.
    @Test func backspaceWithCommandEndsAFollowedSeriesAndACreator() async throws {
        let list = VodFollowSamples.list, row = list.rows[1].id
        var asked = [VodFollowListMenuItem](), actions = VodFollowListActions()
        actions.perform = { item, model, _ in if model.id == row { asked.append(item) } }
        let stage = await RoomPageStage(VodFollowListBody(data: list, actions: actions, requestedFocus: .row(row)), size: CGSize(width: 1100, height: 760))
        await stage.settle(20)
        for character in ["\u{7F}", "\u{8}"] { try await stage.press(character, code: 51, modifiers: .command) }
        #expect(asked == [.unsubscribe, .unsubscribe])
        // Held down it asks once.
        try await stage.press("\u{7F}", code: 51, modifiers: .command, isRepeat: true)
        #expect(asked.count == 2)
        stage.close()

        let data = VodFollowSamples.creators(), creator = CreatorSelection.creator(data.creators[0].id)
        var ran: [(CreatorSelection, CreatorCommand)] = []
        let page = await RoomPageStage(CreatorFollowBody(data: data, actions: CreatorFollowActions(invoke: { selection, command, _ in ran.append((selection, command)) }),
                                                         referenceDate: VodFollowSamples.date, requestedFocus: .init(selection: creator)),
                                       size: CGSize(width: 1100, height: 760))
        defer { page.close() }
        await page.settle(20)
        for character in ["\u{7F}", "\u{8}"] { try await page.press(character, code: 51, modifiers: .command) }
        #expect(ran.count == 2 && ran.allSatisfy { $0.0 == creator && $0.1 == .remove }, "\(ran)")
    }
}
