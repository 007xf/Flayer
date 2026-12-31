import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// 最近播放 as a wall by day, and the rules all pages of big lines share.
@Suite("Recents page", .serialized)
@MainActor struct RecentsPageTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }()

    private static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    @Test func aDayIsTodayYesterdayThisWeekOrEarlier() {
        // A Thursday.
        let now = Self.date("2026-05-14T09:00:00Z")
        func day(_ text: String) -> RecentsDay { RecentsDay.of(Self.date(text), now: now, calendar: Self.calendar) }
        #expect(day("2026-05-14T00:00:00Z") == .today && day("2026-05-13T23:59:59Z") == .yesterday && day("2026-05-13T00:00:00Z") == .yesterday)
        #expect(day("2026-05-12T23:00:00Z") == .thisWeek && day("2026-05-11T00:00:00Z") == .thisWeek)
        #expect(day("2026-05-10T23:59:59Z") == .earlier && day("2025-05-14T09:00:00Z") == .earlier)
        #expect(day("2026-05-20T09:00:00Z") == .today, "the clock of another Mac runs ahead")
        // On a Monday yesterday belongs to the week before, and is still yesterday.
        #expect(RecentsDay.of(Self.date("2026-05-10T12:00:00Z"), now: Self.date("2026-05-11T09:00:00Z"), calendar: Self.calendar) == .yesterday)
    }

    private static func titles(_ names: [String] = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"]) -> [HomeTitle] {
        names.enumerated().map { index, name in
            var title = HomeFixtures.title(name + ".mkv", position: index == 3 ? 0 : 1200, watched: index == 3)
            title.key = "fixture-\(index)"
            title.lastPlayed = HomeFixtures.epoch.addingTimeInterval(-Double(index) * 86_400)
            return title
        }
    }

    @Test func theRowsKeepTheirOrderAndSayWhatIsLeftAndWhereTheFilmIs() throws {
        let titles = Self.titles()
        let groups = RecentsRow.groups(titles, now: HomeFixtures.epoch, calendar: Self.calendar)
        #expect(groups.flatMap(\.rows).map(\.id) == titles.map(\.key))
        #expect(groups.first?.day == .today && Set(groups.map(\.day)).count == groups.count && groups.allSatisfy { !$0.rows.isEmpty })
        let rows = groups.flatMap(\.rows)
        #expect(rows[0].state == titles[0].remainingText && rows[3].state == FL("已看完"))
        #expect(rows.allSatisfy { $0.source == "Shelf" }, "a disk is called by its name")
        #expect(RecentsRow.source(of: URL(fileURLWithPath: "/tmp/a.mkv")) == FL("本机"))
        #expect(rows[0].spoken.contains(titles[0].displayTitle) && rows[0].spoken.contains(rows[0].state) && rows[0].spoken.contains("Shelf"))
    }

    @Test func theColumnsAreAsWideAsTheirTextAndStackWhenTheWindowIsNarrow() {
        func fit(_ titles: [String], width: CGFloat, scale: CGFloat = 1) -> RoomRowColumns {
            RoomRowColumns.fit(titles: titles, facts: [["剩余 38 分钟"], ["本机"]], available: width, textScale: scale, minimumTitle: 206, minimumFact: 154)
        }
        #expect(fit(["时轨之门"], width: 900) == RoomRowColumns(title: 206, facts: [154, 154], stacked: false))
        let long = fit([String(repeating: "雾港的回声", count: 4)], width: 900)
        #expect(long.title > 206 && long.title <= 900 - 308 && !long.stacked)
        #expect(fit([String(repeating: "雾港的回声", count: 40)], width: 900).title == CGFloat(592), "a name never pushes the facts out")
        #expect(fit(["时轨之门"], width: 420).stacked && fit(["时轨之门"], width: 640, scale: 1.4).stacked)
    }

    @Test func aRowTheArrowsReachIsBroughtBetweenTheTopRowAndTheLowerEdge() throws {
        #expect(RoomRowRest.anchor(for: CGRect(x: 0, y: 300, width: 600, height: 46), viewport: 760) == nil)
        for (y, wanted) in [(CGFloat(40), RoomMetrics.pageTop), (740, 760 - RoomMetrics.margin - 46)] {
            let anchor = try #require(RoomRowRest.anchor(for: CGRect(x: 0, y: y, width: 600, height: 46), viewport: 760))
            // `scrollTo` puts the anchor of the row on the anchor of the window.
            #expect(abs(anchor.y * (760 - 46) - wanted) < 0.01)
        }
    }

    @Test func aFilmComesOntoTheGroundOnlyWhenThePointerRests() async {
        let dwell = RoomDwell()
        var shown: [String] = []
        dwell.rest(on: "a", after: 0.05) { shown.append("a") }
        dwell.rest(on: "b", after: 0.05) { shown.append("b") }
        dwell.leave("a")
        #expect(dwell.pending == AnyHashable("b"), "leaving a row that is not waited for changes nothing")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(shown == ["b"])
        dwell.rest(on: "c", after: 0.05) { shown.append("c") }
        dwell.leave("c")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(shown == ["b"])
    }

    // MARK: In a window

    @MainActor private final class Seen {
        var opened: [String] = [], played: [String] = [], chosen: [String] = []
        /// How often the films were put into days.
        var arranged = 0
        var now = HomeFixtures.epoch
    }

    /// The page as the home page hosts it: a tile can be asked for.
    private struct Host: View {
        let titles: [HomeTitle]
        let home: FlayerHomeService
        let seen: Seen
        let height: CGFloat
        let restore: String?
        let art: RecentsArt

        var body: some View {
            ScrollViewReader { proxy in
                RoomPage(page: "recents", focus: .soft) { _ in
                    RecentsPage(titles: titles, home: home, art: art, clock: { seen.now }, choose: { seen.chosen.append($0.key) },
                                perform: { action, title in if action == .play { seen.played.append(title.key) } },
                                openDetail: { title, _ in seen.opened.append(title.key) }, restoreFocusKey: restore, arranged: { seen.arranged += 1 })
                }
                .coordinateSpace(.named(HomeWallGeometry.space))
                .environment(\.homeWallScroll, HomeWallScroll(viewportHeight: height, scrollTo: { proxy.scrollTo($0, anchor: $1) }))
            }
        }
    }

    private func withPage(_ size: CGSize = CGSize(width: 1180, height: 1100), scale: CGFloat = 1, titles: [HomeTitle]? = nil, restore: String? = nil,
                          monitor: FlayerWindowController? = nil, _ run: (Seen, [HomeTitle], RoomPageStage) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "recents-page"); defer { rig.finish() }
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
        let titles = titles ?? Self.titles(), seen = Seen(), frame = RoomLayout.frame(windowSize: size)
        let page = Host(titles: titles, home: home, seen: seen, height: size.height, restore: restore, art: RecentsArt(posters: home.posters))
        let stage = await RoomPageStage(page.environment(\.roomFrame, frame), size: CGSize(width: frame.contentWidth, height: size.height), textScale: scale, monitor: monitor)
        defer { stage.close() }
        #expect(await stage.until { stage.frames["home.recents.row.fixture-0"] != nil })
        try await run(seen, titles, stage)
    }

    private static func wall(_ size: CGSize, scale: CGFloat = 1) -> (columns: Int, width: CGFloat) { RoomLayout.frame(windowSize: size).stillWall(textScale: scale) }

    @Test func theTitleTheDaysAndTheTilesStandWhereTheDesignHasThem() async throws {
        let size = CGSize(width: 1180, height: 1100), wall = Self.wall(size), gap = RoomLayout.frame(windowSize: size).pictureGap
        #expect(wall.columns == 3)
        try await withPage(size) { _, _, stage in
            let title = try #require(stage.frames["home.recents.title"]), tiles = try (0..<4).map { try #require(stage.frames["home.recents.row.fixture-\($0)"]) }
            // In the content column: 248 from the edge of the window, less the sidebar.
            #expect(title.minX == 32 && title.minY == 96, "\(title)")
            #expect(tiles.allSatisfy { abs($0.width - wall.width) < 0.6 } && abs(tiles[0].minX - 32) < 0.6, "\(tiles)")
            // The third and the fourth film were played on two days of the same week.
            #expect(tiles[2].minY == tiles[3].minY && abs(tiles[3].minX - tiles[2].maxX - gap) < 0.6, "\(tiles)")
            let days = try [RecentsDay.today, .yesterday, .thisWeek].map { try #require(stage.frames["home.recents.day.\($0.rawValue)"]) }
            for (day, tile) in zip(days, tiles) { #expect(abs(tile.minY - day.maxY - RoomMetrics.shelfHeadGap) < 1.1 && abs(day.minX - 32) < 0.6, "\(day) \(tile)") }
            #expect(abs(days[1].minY - tiles[0].maxY - FlayerSpace.xxl) < 1.1, "\(days[1]) \(tiles[0])")
        }
    }

    @Test func aClickOpensTheFilmAndADoubleClickPlaysIt() async throws {
        try await withPage { seen, _, stage in
            try await stage.click("home.recents.row.fixture-1")
            #expect(await stage.until { !seen.opened.isEmpty })
            #expect(seen.opened == ["fixture-1"] && seen.played.isEmpty)
            try await stage.click("home.recents.row.fixture-2", count: 2)
            #expect(await stage.until { !seen.played.isEmpty })
            #expect(seen.played == ["fixture-2"])
        }
    }

    @Test func theMenuKeyOpensTheMenuOfTheTileThatHasTheKeyboard() async throws {
        let shown = HomeMenuAnchor.present
        defer { HomeMenuAnchor.present = shown }
        var menus: [NSMenu] = []
        HomeMenuAnchor.present = { menu, _, _ in menus.append(menu); return false }
        try await withPage(restore: "fixture-1") { seen, _, stage in
            #expect(await stage.until { seen.chosen.last == "fixture-1" })
            try await stage.press(String(UnicodeScalar(NSMenuFunctionKey)!), code: 110)
            #expect(menus.count == 1)
            let play = try #require(menus.first?.items.firstIndex { $0.title == HomeTitleAction.play.title }, "\(menus.first?.items.map(\.title) ?? [])")
            menus[0].performActionForItem(at: play)
            #expect(seen.played == ["fixture-1"] && seen.opened.isEmpty)
            // Return still opens it: one stop of the keyboard, not two.
            try await stage.press("\r", code: 36)
            #expect(seen.opened == ["fixture-1"])
        }
    }

    @Test func aNarrowWindowWithLargeTextKeepsEveryTileInsideTheWindow() async throws {
        try await withPage(CGSize(width: 520, height: 1800), scale: FlayerTextSize.largest.scale) { _, titles, stage in
            let tiles = titles.compactMap { stage.frames["home.recents.row." + $0.key] }
            #expect(tiles.count == titles.count && tiles.allSatisfy { $0.minX >= 0 && $0.maxX <= 520 }, "\(tiles)")
            for (index, tile) in tiles.enumerated() { #expect(tiles[(index + 1)...].allSatisfy { !$0.insetBy(dx: 0.5, dy: 0.5).intersects(tile) }, "\(tiles)") }
            _ = try stage.picture()
        }
    }

    @Test func aLongFileNameIsCutUnderItsPictureAndMovesNothing() async throws {
        var titles = Self.titles()
        titles[2].displayTitle = String(repeating: "晴空物语的完整录像", count: 12) // l10n-ignore
        for width in [CGFloat(1180), 1600] {
            let size = CGSize(width: width, height: 1200), wall = Self.wall(size)
            try await withPage(size, titles: titles) { _, _, stage in
                let long = try #require(stage.frames["home.recents.row.fixture-2"]), other = try #require(stage.frames["home.recents.row.fixture-3"])
                #expect(abs(long.width - wall.width) < 0.6 && long.size == other.size && long.minY == other.minY, "\(width): \(long) \(other)")
            }
        }
    }

    private static func manyTitles(_ count: Int) -> [HomeTitle] {
        let first = titles()[0]
        return (0..<count).map { index in
            var title = first
            title.key = "fixture-\(index)"
            title.displayTitle = "时轨之门 \(index)" // l10n-ignore
            title.lastPlayed = HomeFixtures.epoch.addingTimeInterval(-Double(index) * 3600)
            return title
        }
    }

    private static let short = CGSize(width: 1180, height: 760)

    /// Where an arrow goes from a film of a long history.
    private static func next(from key: String, _ direction: HomeLayout.Direction, in titles: [HomeTitle]) -> String? {
        RecentsWall.move(from: key, days: RecentsRow.groups(titles, now: HomeFixtures.epoch).map { $0.rows.map(\.id) }, columns: wall(short).columns, direction: direction)
    }

    @Test func aLongHistoryBuildsTheRowsInSightAndIsArrangedOnceHoweverTheChosenRowMoves() async throws {
        let titles = Self.manyTitles(2000)
        try await withPage(Self.short, titles: titles, restore: "fixture-0") { seen, _, stage in
            @MainActor func built() -> Int { stage.frames.keys.filter { $0.hasPrefix("home.recents.row.") }.count }
            #expect(built() >= 6 && built() <= 60, "\(built()) rows for a window of 760")
            #expect(await stage.until { seen.chosen.last == "fixture-0" }, "the row that was left has the keyboard")
            try await stage.press("\u{F703}", code: 124)
            #expect(await stage.until { seen.chosen.last == "fixture-1" })
            #expect(seen.arranged == 1, "another film on the ground is no reason to measure 2000 captions again")
            // Past what is built: the list scrolls to the row and hands it the keyboard.
            for _ in 0..<70 { try await stage.press("\u{F703}", code: 124) }
            #expect(await stage.until { seen.chosen.last == "fixture-71" }, "\(seen.chosen.suffix(3))")
            #expect(built() < 400 && seen.arranged == 1, "\(built()) rows, arranged \(seen.arranged) times")
        }
    }

    /// Only the lines in sight are built: the one that has the keyboard must stay the place the arrows go on from.
    @Test func theArrowsGoOnFromALineThatWasScrolledFarAway() async throws {
        let titles = Self.manyTitles(2000), below = Self.next(from: "fixture-0", .down, in: titles)
        try await withPage(Self.short, titles: titles, restore: "fixture-0") { seen, _, stage in
            #expect(await stage.until { seen.chosen.last == "fixture-0" })
            try await stage.scroll(to: 20_000)
            try await stage.press("\u{F701}", code: 125)
            #expect(await stage.until { seen.chosen.last == below }, "\(seen.chosen.suffix(3))")
        }
    }

    /// The window hears every key first and gives the arrows and Return to the player unless a control says that it has the keyboard. The
    /// line that has it is taken apart when it is scrolled away; the one that stands in for it says so as well, and no longer than it is there.
    @Test func aLineThatWasScrolledFarAwayKeepsTheKeysFromThePlayer() async throws {
        let f = try PlayerChromeFixture(), keys = RoomPageStage.monitor(for: f.session, page: .recents), focus = f.session.ui.keyboardFocus
        try #require(f.session.controller.commandRuntime?.mediaService?.preferences.controlsSystemVolume != true, "the keys must not reach the volume of this Mac")
        var fullscreen = 0
        let titles = Self.manyTitles(2000), below = Self.next(from: "fixture-0", .down, in: titles)
        keys.fullscreenToggler = { _ in fullscreen += 1 }
        try await withPage(Self.short, titles: titles, restore: "fixture-0", monitor: keys) { seen, _, stage in
            #expect(await stage.until { seen.chosen.last == "fixture-0" })
            focus.setFocusMovedByKeyboard(true)
            #expect(focus.holdsKeys, "the line in sight")
            let volume = f.session.model.volume
            try await stage.scroll(to: 20_000)
            #expect(await stage.until { stage.frames["home.recents.row.fixture-0"] != nil && focus.owners.count == 1 }, "\(focus.owners.count) controls have the keyboard")
            try await stage.press("\r", code: 36)
            try await stage.press("\u{F701}", code: 125)
            #expect(await stage.until { seen.chosen.last == below }, "\(seen.chosen.suffix(3))")
            #expect(stage.takenByWindow.isEmpty && fullscreen == 0 && f.session.model.volume == volume, "\(stage.takenByWindow)")
            #expect(focus.owners.count == 1, "the stand-in is gone, the line it went on to has the keyboard")

            try await stage.scroll(to: 20_000)
            #expect(await stage.until { focus.isActive })
            stage.host.rootView = AnyView(EmptyView())
            #expect(await stage.until { !focus.isActive }, "nothing is left of the page")
            try await stage.press("\u{F701}", code: 125)
            #expect(stage.takenByWindow == [125], "and the arrows are the player's again")
        }
    }

    @Test func atMidnightTheRowsMoveToTheirNewDays() async throws {
        try await withPage { seen, _, stage in
            #expect(stage.frames["home.recents.day.\(RecentsDay.today.rawValue)"] != nil && seen.arranged == 1)
            seen.now = HomeFixtures.epoch.addingTimeInterval(86_400)
            stage.forget()
            NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
            #expect(await stage.until { seen.arranged == 2 && stage.frames["home.recents.day.\(RecentsDay.yesterday.rawValue)"] != nil })
            #expect(stage.frames["home.recents.day.\(RecentsDay.today.rawValue)"] == nil, "nothing was played today")
        }
    }
}
