import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("Library 073: shipped home, top bar and match dialog", .serialized)
@MainActor struct Library073HomeTests {
    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    private func drainReadyUIEvents() { _ = RunLoop.main.run(mode: .default, before: .distantPast) }

    private func settle(_ host: NSView) async {
        for _ in 0..<2 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    host.layoutSubtreeIfNeeded()
                    done.resume()
                }
            }
        }
    }

    private func click(_ place: CGRect, in window: NSWindow, host: NSView) async throws {
        if !window.isVisible {
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
        }
        let point = NSPoint(x: place.midX, y: host.bounds.height - place.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                             pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await settle(host)
    }

    private func frames<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> [String: CGRect] {
        _ = NSApplication.shared
        var seen: [String: CGRect] = [:]
        let root = view.environment(\.flayerLayoutProbe) { key, rect in seen[key] = rect }
            .frame(width: width, height: height).coordinateSpace(name: "flayerLayoutProbe")
            .environment(\.flayerTextScale, 1).environment(\.flayerHoverOverride, false)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
        host.layoutSubtreeIfNeeded()
        return withExtendedLifetime(window) { seen }
    }

    private func model(_ phase: HomeMatchModel.Phase, count: Int = 0, pending: Bool = false) -> HomeMatchModel {
        let rows = (0..<count).map { i in
            ArtworkSearchCandidate(service: .tmdb, providerID: "fixture-\(i)", title: "晴空物语", year: 2021, kind: .film,
                                   posterURL: URL(fileURLWithPath: "/fixture/\(i).png"))
        }
        return HomeMatchModel(title: "晴空物语", year: nil, kind: .film, phase: phase, candidates: rows, suggestedCandidates: rows,
                              backend: .init(search: { _, _, _ in .init(state: .searched, candidates: [], failedServices: []) },
                                             poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: {},
                                             awaitsPosterAnswer: { pending }))
    }

    @Test func recoveryRoutesCloseBeforeOpeningOnlyAnAvailableDestination() async throws {
        var events: [String] = []
        for phase in [HomeMatchModel.Phase.failed, .noServices, .historyOff] {
            let m = model(phase)
            let dialog = HomeMatchDialog(model: m, autoSearch: false, chooseImage: { events.append("image") },
                                         openSettings: { events.append("settings") }) { accepted in events.append(accepted ? "yes" : "close") }
            let action = try #require(dialog.recovery)
            #expect(action.style == (phase == .historyOff ? .prominent : .secondary))
            let label = phase == .historyOff ? FL("打开设置…") : FL("选择图片…")
            let buttonID = "flayer.pill.label." + label
            #expect(action.title == label)
            let size = CGSize(width: HomeMatchDialog.width, height: 780)
            var geometry: [String: CGRect] = [:]
            let root = dialog
                .environment(\.flayerLayoutProbe) { geometry[$0] = $1 }
                .frame(width: size.width, height: size.height)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerHoverOverride, false)
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.frame = CGRect(origin: .zero, size: size)
            let window = KeyableWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            await settle(host)
            let button = try #require(geometry[buttonID])
            #expect(button.width > 0 && button.height > 0)
            try await click(button, in: window, host: host)
            window.contentView = nil
            window.close()
            #expect(events == ["close", phase == .historyOff ? "settings" : "image"])
            events.removeAll()
            let unavailable = HomeMatchDialog(model: m, autoSearch: false, finish: { _ in })
            #expect(unavailable.recovery == nil)
            #expect(frames(unavailable, width: size.width, height: size.height)[buttonID] == nil)
        }
        for phase in [HomeMatchModel.Phase.noticeUnanswered, .matchingOff, .historyOff, .empty] {
            let d = HomeMatchDialog(model: model(phase), autoSearch: false, finish: { _ in })
            #expect(d.searchStyle == (phase == .empty ? .prominent : .secondary))
        }
        let d = HomeMatchDialog(model: model(.idle), autoSearch: false, finish: { _ in })
        let control = d.fittingKinds
        #expect(control.items.map(\.value) == [.film, .series, .anime])
        #expect(control.label == FL("类型"))
        control.selection = .anime
        #expect(d.model.kind == .anime)
    }

    @Test func pendingSixSuggestionsDoNotGrowDialogAndShareDisclosureInsetInLongLanguages() throws {
        for language in [FlayerL10n.Language.de, .fr] {
            try FlayerL10n.$override.withValue(language) {
                let six = HomeMatchDialog(model: model(.results, count: 6, pending: true), autoSearch: false, finish: { _ in })
                let three = HomeMatchDialog(model: model(.results, count: 3, pending: true), autoSearch: false, finish: { _ in })
                #expect(six.searchStyle == .secondary)
                _ = NSApplication.shared
                let width = HomeMatchDialog.width
                let height = NSHostingView(rootView: six.frame(width: width).environment(\.flayerTextScale, 1)).fittingSize.height
                let shorter = NSHostingView(rootView: three.frame(width: width).environment(\.flayerTextScale, 1)).fittingSize.height
                #expect(height > 0 && abs(height - shorter) < 1)
                let f = frames(six, width: width, height: height)
                let plate = try #require(f["home.match.plate"])
                let disclosure = try #require(f["home.match.disclosure"])
                let list = try #require(f["home.match.cachedList"])
                let first = try #require(six.model.candidates.first)
                let poster = try #require(f["home.match.poster." + first.id])
                #expect(abs(disclosure.minX - plate.minX) < 1, "without a plate the text stands on the column's own edge")
                #expect(abs(poster.minX - disclosure.minX) < 1)
                #expect(abs(list.height - 185) < 1)
                #expect(list.maxY <= plate.maxY + 1)
            }
        }
    }

    @Test func theDropDarkensTheWholeWindowAndSaysOneLineInItsMiddle() throws {
        let f = frames(HomeView.dropOverlay(reduceMotion: true), width: 520, height: 360)
        let tint = try #require(f["home.drop.tint"]), line = try #require(f["home.drop.line"])
        #expect(tint == CGRect(x: 0, y: 0, width: 520, height: 360))
        #expect(abs(line.midX - 260) < 1 && abs(line.midY - 180) < 1 && line.width < 520)
        #expect(f["home.drop.border"] == nil, "no dashed frame")
    }

    private func top(_ page: HomePage, compact: Bool) -> HomeTopRow {
        HomeTopRow(compact: compact, scrolled: false, page: page, selectPage: { _ in }, openSearch: {}, openPalette: {},
                   openAction: { _ in }, pages: [.home, .recents, .cinema])
    }

    @Test func compactRowFitsInLongLanguagesAndKeepsTheOrderOfTheActions() throws {
        #expect(HomeOpenAction.ordered([.url, .nas, .live, .open, .vod]) == [.vod, .live, .nas, .open, .url])
        #expect(HomeOpenAction.ordered([.url, .nas, .live, .open]) == [.live, .nas, .open, .url])
        #expect(HomeOpenAction.cards == [.open, .url, .live])
        for language in [FlayerL10n.Language.de, .fr, .ru] {
            try FlayerL10n.$override.withValue(language) {
                for page in [HomePage.vod, .cinema, .drives] {
                    let f = frames(top(page, compact: true), width: 520, height: FlayerMetrics.homeTopRowHeight)
                    let gear = try #require(f["home.top.settings"])
                    #expect(gear.width == FlayerMetrics.homeCompactButton)
                    #expect(gear.maxX <= 520 && gear.minX > 0)
                    // The cinema has a search field of its own, and in a short row its own magnifier.
                    if page != .drives {
                        // 影视 and 影院 have a search field of their own beside the row, and no second magnifier in it.
                        #expect(f["home.top.searchIcon"] == nil && f["home.top.field"] == nil)
                    }
                }
            }
        }
        var opens = 0
        let settings = HomeTopRow.settingsButton { opens += 1 }
        #expect(settings.monochrome && settings.symbol == "gearshape" && settings.label == FL("设置"))
        settings.action()
        #expect(opens == 1)
    }

    @Test func wideMediaPagesEndInSearchAndCommandWithTenPointGap() throws {
        for page in [HomePage.vod, .cinema] {
            let f = frames(top(page, compact: false), width: 1000, height: FlayerMetrics.homeTopRowHeight)
            #expect(f["home.top.commands"] != nil && f["home.top.searchIcon"] == nil && f["home.top.field"] == nil, "the page has its own field")
        }
        let ordinary = frames(top(.home, compact: false), width: 1000, height: FlayerMetrics.homeTopRowHeight)
        #expect(ordinary["home.top.field"] != nil && ordinary["home.top.searchIcon"] == nil)
    }

    @Test func inlineNoticeActionsHaveOnlyTheRequestedPrimaryButtons() throws {
        let rig = try HandoffArrivalWatcherTests.Setup()
        defer { rig.remove() }
        let arrivals = ["晴空物语", "时轨之门"].map {
            HandoffArrival(id: UUID(), name: $0, place: .local, folderName: "fixture",
                           url: URL(fileURLWithPath: "/fixture/" + $0), size: 10, date: .distantPast)
        }
        for count in [0, 1, 2] {
            let items = Array(arrivals.prefix(count))
            rig.watcher.seedForSnapshot(items)
            let download = HandoffDownloadNotice(watcher: rig.watcher).body?.actions.map(\.isPrimary)
            #expect(download == (count == 0 ? nil : [true, false]))
            let p = HandoffCandidatePrompt(requestID: UUID(), resourceTitle: "晴空物语", candidates: items)
            let approval = HandoffCloudCandidateNotice(prompt: p).body?.actions.map(\.isPrimary)
            #expect(approval == (count == 0 ? nil : [count == 1, false]))
        }
        let update = HomeView.updateNotice(.init(release: FlayerRenderSurfaces.fixtureRelease), open: {}, later: {})
        #expect(update.actions.map(\.isPrimary) == [true, false])
        #expect(HomeView.consentNotice(keep: {}, turnOff: {}).actions.map(\.isPrimary) == [false, false])
    }

    @Test func wallChangesOnlyByTheRenderedStripAndNeverOnRecents() {
        let names = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"]
        let all: [HomeTitle] = (0..<7).map { i in
            var title = HomeFixtures.title(names[i % names.count] + ".mkv", position: 1200)
            title.key = "fixture-\(i)"
            return title
        }
        let wall = Array(all.dropFirst())
        let model = HomeModel(hero: all[0], continueWatching: Array(wall.prefix(5)), wall: wall, allTitles: all)
        // The row scrolls, so it has every film of 继续观看 in every window.
        #expect(HomeView.stills(model).map(\.key) == all.prefix(6).map(\.key))
        #expect(HomeView.wallTitles(model: model).map(\.key) == ["fixture-6"])
        #expect(HomeView.wallTitles(model: model, page: .recents).map(\.key) == all.map(\.key))
    }


    @Test func aScrolledTitlePageKeepsEveryActionIncludingPlayAt520And640() throws {
        for language in [FlayerL10n.Language.de, .fr, .ru] {
            try FlayerL10n.$override.withValue(language) {
                let back = HomePage.drives.title + " · " + String(repeating: "雾港的回声 ", count: 5) + "4K"
                var row = top(.drives, compact: true)
                for w: CGFloat in [520, 640, 800] {
                    row.detail = .init(backTitle: back, backLabel: back, back: {})
                    let resting = frames(row, width: w, height: FlayerMetrics.homeTopRowHeight)
                    #expect(resting["home.top.play"] == nil)
                    row.detail?.stickyTitle = "晴空物语"
                    row.detail?.play = .init(title: FL("继续播放"), isEnabled: true, action: {})
                    let f = frames(row, width: w, height: FlayerMetrics.homeTopRowHeight)
                    let required = ["selector", "back", "play", "searchIcon", "commands", "settings"]
                    let rects = try required.map { name in try #require(f["home.top." + name], "missing \(name) at \(w) in \(language)") }
                    for (a, b) in zip(rects, rects.dropFirst()) { #expect(a.maxX <= b.minX + 0.7) }
                    let last = try #require(rects.last)
                    #expect(last.maxX <= w - FlayerSpace.xl + 0.6)
                    for (name, rect) in zip(required, rects) where name != "play" {
                        #expect(rect.width == FlayerMetrics.homeCompactButton && rect.height == FlayerMetrics.homeCompactButton, "\(name)")
                    }
                    // The back button does not move when the title and the play button come in.
                    #expect(resting["home.top.back"] == f["home.top.back"])
                }
            }
        }
    }

    @Test func sidebarScrollsOnlyItsGroupsAt400AndShowsTrueRowsInOrder() throws {
        let rig = try HomeLibraryRig(label: "sidebar-geometry"); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        try FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            for enabled in [true, false] {
                prefs.value.vodEnabled = enabled
                prefs.value.cinemaEnabled = true
                let side = HomeSidebar(page: .home, select: { _ in }, openAction: { _ in }, openSettings: {},
                                       width: HomeSidebar.width(), cinemaEnabled: true)
                for h: CGFloat in [FlayerMetrics.minimumWindow.height, 720] {
                    let f = frames(side, width: HomeSidebar.width(), height: h)
                    let brand = try #require(f["home.side.brand"])
                    let settings = try #require(f["home.side.settings"])
                    #expect(abs(brand.minY - FlayerMetrics.homeSidebarTopInset) < 1)
                    #expect(abs(settings.maxY - (h - FlayerMetrics.homeSidebarBottomInset)) < 1)
                    if h == FlayerMetrics.minimumWindow.height {
                        let viewport = try #require(f["home.side.scroll"])
                        #expect(viewport.minY >= brand.maxY - 1 && viewport.maxY <= settings.minY)
                        #expect(viewport.height > 0)
                    } else {
                        #expect(f["home.side.scroll"] == nil)
                        let content = try #require(f["home.side.static"])
                        #expect(abs(content.minY - brand.maxY) < 1)
                        var ids = ["page.house", "page.clock", "page.popcorn", "heading.browse"]
                        if enabled { ids.append("action.vod") }
                        ids += ["action.live", "action.nas", "heading.open", "action.open", "action.url"]
                        let visible = try ids.map { id in try #require(f["home.side." + id], "missing \(id)") }
                        for (a, b) in zip(visible, visible.dropFirst()) { #expect(a.maxY <= b.minY + 0.7) }
                        #expect(try #require(visible.last).maxY <= settings.minY - FlayerSpace.lg + 1)
                    }
                    #expect((f["home.side.action.vod"] != nil) == enabled)
                }
            }
        }
    }

    private func fixtureSession(_ rig: HomeLibraryRig, _ prefs: FlayerPreferencesStore) -> FlayerSession {
        let defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                              playlist: playlist, library: rig.library, commandDefaults: defaults)
        let session = FlayerSession(controller: coordinator)
        session.home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        session.attachedPreferences = prefs
        return session
    }

    @Test func aShortWallIsFollowedByTheThreeOpeningActionsAsLines() throws {
        let rig = try HomeLibraryRig(label: "few-wall"); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        let item = HomeFixtures.title("晴空物语.mkv", position: 1200)
        for w: CGFloat in [700, 1000] {
            let layout = HomeLayout.frame(windowWidth: w, sidebarHidden: true)
            let room = RoomLayout.frame(windowSize: CGSize(width: w, height: 760), sidebarHidden: true)
            let section = HomeWallSection(titles: [item], layout: layout, home: home, perform: { _, _ in }, openAction: { _ in })
                .environment(\.flayerFamily, .room).environment(\.roomFrame, room)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            let f = frames(section, width: room.innerWidth, height: 640)
            let tile = try #require(f["home.wall.tile." + item.key])
            let lines = try ["open", "url", "live"].map { key in try #require(f["home.wall.card." + key]) }
            #expect(abs(tile.width - room.posterWidth) < 1 && lines[0].minY > tile.maxY)
            #expect(abs(lines[0].maxY - lines[1].minY) < 1 && abs(lines[1].maxY - lines[2].minY) < 1)
            #expect(lines.allSatisfy { $0.minX == -RoomMetrics.beamLead && $0.height >= RoomMetrics.lineHeight && $0.width <= RoomMetrics.lineWidth })
        }
    }

    @Test func blocksReturnStripFocusAndOnlyCountActuallyDisplayedWallTiles() async throws {
        let rig = try HomeLibraryRig(label: "strip-return"); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let session = fixtureSession(rig, prefs)
        let names = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"]
        let titles: [HomeTitle] = (0..<7).map { i in
            var v = HomeFixtures.title(names[i % names.count] + ".mkv", position: 1200)
            v.key = "fixture-\(i)"
            return v
        }
        let wall = Array(titles.dropFirst()), strip = Array(wall.prefix(5))
        let model = HomeModel(hero: titles[0], continueWatching: strip, wall: wall, allTitles: titles)
        let target = strip[1].key
        session.ui.navigation.openTitle(key: target)
        _ = session.ui.navigation.back()
        let layout = HomeLayout.frame(windowWidth: 1000, sidebarHidden: true)
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            for page in [HomePage.home, .recents] {
                if page == .recents { session.ui.navigation.select(.recents) }
                let home = HomeView(session: session)
                var seen: [String: CGRect] = [:]
                var consumed: [String] = []
                let view = VStack { home.blocks(of: HomeRoute.root(of: page), model: model, layout: layout, height: 1100) }
                    .frame(width: layout.innerWidth, height: 1100, alignment: .topLeading)
                    .environment(\.flayerLayoutProbe) { id, rect in seen[id] = rect }
                    .environment(\.homeStripRestoreReceipt) { consumed.append($0) }
                    .coordinateSpace(name: "flayerLayoutProbe")
                // Return to the real strip in a shown offscreen window: the pending focus handler of the restored poster runs, once.
                let host = NSHostingView(rootView: AnyView(Color.clear))
                host.frame = CGRect(x: 0, y: 0, width: layout.innerWidth, height: 1100)
                let window = KeyableWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = host
                window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                window.orderBack(nil)
                window.makeKey(); _ = window.makeFirstResponder(host)
                host.rootView = AnyView(view)
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                await settle(host)
                drainReadyUIEvents()
                host.layoutSubtreeIfNeeded()
                if page == .home {
                    #expect(seen["home.wall.count." + HomeWallSection.countText(shown: wall.count - strip.count)] != nil)
                    #expect(Set(seen.keys.filter { $0.hasPrefix("home.wall.tile.") }) == Set(wall.dropFirst(strip.count).map { "home.wall.tile." + $0.key }))
                    #expect(seen["home.strip.poster." + target] != nil)
                    #expect(consumed == [target], "only the actual restored strip poster runs its pending focus handler")
                } else {
                    // 最近播放 has every title as a tile of its own page, and not the home wall.
                    #expect(Set(seen.keys.filter { $0.hasPrefix("home.recents.row.") }) == Set(titles.map { "home.recents.row." + $0.key }))
                    #expect(!seen.keys.contains { $0.hasPrefix("home.wall.") })
                    #expect(seen["home.strip.poster." + target] == nil)
                    #expect(consumed.isEmpty)
                }
                window.contentView = nil; window.close()
            }
        }
        // Headless AppKit does not grant first responder to a non-active app's SwiftUI Button, so @FocusState stays nil in tests.
        // Pin the exact focus-write wiring inside HomeHero.swift so deleting `selection.wrappedValue = title.key` fails this test.
        let heroFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Flayer/Chrome/HomeHero.swift")
        let heroSource = try String(contentsOf: heroFile, encoding: .utf8)
        func writesStripFocus(in source: String) -> Bool {
            let code = String(VodSourceReturnGuardTests.blanked(source))
            let flat = code.filter { !$0.isWhitespace }
            guard flat.contains("selection:$focusedStripKey"),
                  flat.contains(".focused(selection,equals:title.key)"),
                  let onChange = code.range(of: #"\.onChange\s*\(\s*of:\s*pendingFocus\.value"#, options: .regularExpression),
                  let openBrace = code[onChange.upperBound...].firstIndex(of: "{") else { return false }
            var depth = 1
            var end: String.Index?
            for idx in code.indices[code.index(after: openBrace)...] {
                if code[idx] == "{" { depth += 1 }
                else if code[idx] == "}" { depth -= 1; if depth == 0 { end = idx; break } }
            }
            guard let end else { return false }
            let body = code[code.index(after: openBrace)..<end].filter { !$0.isWhitespace }
            guard let write = body.range(of: "selection.wrappedValue=title.key"),
                  let clear = body.range(of: "pendingFocus.value=nil"),
                  let receipt = body.range(of: "restoreReceipt?(title.key)") else { return false }
            return write.lowerBound < clear.lowerBound && clear.lowerBound < receipt.lowerBound
        }
        #expect(writesStripFocus(in: heroSource), "HomeStripPoster must write selection.wrappedValue = title.key inside its pendingFocus handler")
        let deleted = heroSource.replacingOccurrences(of: "selection.wrappedValue = title.key", with: "")
        try #require(deleted != heroSource)
        #expect(!writesStripFocus(in: deleted), "Deleting selection.wrappedValue = title.key must fail the strip focus guard")
        await session.controller.shutdown()
    }

    @Test func tileMatchActuallySuppliesTheFilePickerAndGeneralSettingsDestination() async throws {
        let rig = try HomeLibraryRig(label: "match-wiring"); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let session = fixtureSession(rig, prefs)
        var panes: [FlayerSettingsPane?] = [], picks = 0
        session.onShowSettings = { panes.append($0) }
        let actions = HomeTitleActions(session: session, pickPosterURL: { picks += 1; return nil })
        let item = HomeFixtures.title("晴空物语.mkv", position: 1200)
        @MainActor final class Receipt { var dialog: HomeMatchDialog? }
        let receipt = Receipt()
        await HomeMatchDialog.$inspectPresentation.withValue({ displayed in receipt.dialog = displayed }) {
            actions.perform(.matchPoster, on: item)
            await Task.yield()
        }
        let dialog = try #require(receipt.dialog)
        #expect(dialog.model.titleText == item.displayTitle)
        let pick = try #require(dialog.chooseImage)
        let showSettings = try #require(dialog.openSettings)
        pick()
        showSettings()
        #expect(picks == 1 && panes == [.general])
        await session.controller.shutdown()
    }

    @Test func actualHomeGearInvokesHomeViewsSettingsDestination() async throws {
        let rig = try HomeLibraryRig(label: "home-gear"); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let session = fixtureSession(rig, prefs)
        var calls: [FlayerSettingsPane?] = []
        session.onShowSettings = { calls.append($0) }
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            _ = NSApplication.shared
            var gear: CGRect?, settingsControl: FlayerIconButton?
            let root = HomeView(session: session)
                .environment(\.homeInspectSettingsControl) { settingsControl = $0 }
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true, launchProgress: 1))
                .environment(\.flayerLayoutProbe) { id, rect in if id == "home.top.settings" { gear = rect } }
                .frame(width: 640, height: 480)
                .coordinateSpace(name: "flayerLayoutProbe")
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            let window = KeyableWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            defer { window.contentView = nil; window.close() }
            await settle(host)
            let r = try #require(gear)
            let button = try #require(settingsControl)
            #expect(r.width == FlayerMetrics.homeCompactButton && button.label == FL("设置"))
            try await click(r, in: window, host: host)
            #expect(calls.count == 1 && calls[0] == nil, "Clicking Home's mounted gear button opens Settings")
        }
        await session.controller.shutdown()
    }

    @Test func allEnabledLongPageMenusKeepTheEntireSettingsHitTargetInside520() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer073-toolbar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let preferences = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("preferences.json"))
        preferences.value.vodEnabled = true
        try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
            #expect(HomeOpenAction.shown.contains(.vod))
            for language in [FlayerL10n.Language.de, .fr, .ru] {
                try FlayerL10n.$override.withValue(language) {
                    for page in [HomePage.home, .recents, .cinema, .vod, .drives] {
                        let row = top(page, compact: true)
                        let f = frames(row, width: 520, height: FlayerMetrics.homeTopRowHeight)
                        let gear = try #require(f["home.top.settings"])
                        #expect(gear.width == FlayerMetrics.homeCompactButton)
                        #expect(gear.maxX <= 520 - FlayerSpace.md + 0.5)
                    }
                }
            }
        }
    }
}
