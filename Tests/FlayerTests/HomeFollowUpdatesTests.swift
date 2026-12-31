import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The home screen's 剧集更新 block: the rules that turn follow records and events into rows, the gate, the click on a system
/// notification and the hand-over to the one 播放第 %@ 集 flow (app-shell 5, 13.2).
@MainActor
@Suite("Home follow updates")
struct HomeFollowUpdatesTests {
    // MARK: Fixtures

    private static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))! }
    private static func date(_ minutes: Int) -> Date { Date(timeIntervalSince1970: 1_790_000_000 + Double(minutes) * 60) }

    private func record(_ n: Int, _ title: String, watchedThrough: Int = 0) -> VodFollowRecord {
        VodFollowRecord(id: Self.id(n), title: title, year: nil, season: nil, subscribedAt: Self.date(0), watchedThrough: watchedThrough,
                        preferences: .init(), nextCheck: Self.date(0))
    }

    private func upgrade(episode: Int, height: Int = 1080) -> VodFollowUpgrade {
        VodFollowUpgrade(episode: episode, sourceID: Self.id(900), line: "line-fixture", height: height)
    }

    private func event(_ n: Int, series: Int, _ kind: VodFollowEvent.Kind, _ episodes: [Int] = [], upgrade: VodFollowUpgrade? = nil, minutes: Int = 0) -> VodFollowEvent {
        VodFollowEvent(id: Self.id(100 + n), subscriptionID: Self.id(series), kind: kind, episodes: episodes, upgrade: upgrade, createdAt: Self.date(minutes))
    }

    private func zh<T>(_ body: () -> T) -> T { FlayerL10n.$override.withValue(.zhHans, operation: body) }

    private let everything: (VodFeature) -> Bool = { _ in true }

    // MARK: Which events may show (app-shell 5.3 step 0, 5.9)

    struct Gate: Sendable {
        let kind: VodFollowEvent.Kind
        let feature: VodFeature
        init(_ kind: VodFollowEvent.Kind, _ feature: VodFeature) { self.kind = kind; self.feature = feature }
    }

    private static let gates: [Gate] = [
        Gate(.gapsFilled, .subscriptionPreferences), Gate(.qualityUpgrade, .subscriptionUpgrades),
        Gate(.firstAvailable, .upcomingSubscriptions), Gate(.episodesAdded, .seriesSubscriptions),
    ]

    private func sample(_ kind: VodFollowEvent.Kind) -> VodFollowEvent {
        event(1, series: 1, kind, kind == .qualityUpgrade ? [] : [4], upgrade: kind == .qualityUpgrade ? upgrade(episode: 4) : nil)
    }

    @Test(arguments: gates)
    func anEventOfASwitchedOffFeatureIsNotShownAndComesBackWhenTheSwitchIsOn(gate: Gate) {
        let records = [record(1, "星环战记")]  // l10n-ignore
        let events = [sample(gate.kind)]
        let off = HomeFollowUpdatesRules.data(records: records, events: events, allows: { $0 != gate.feature })
        #expect(off.rows.isEmpty && off.totalRows == 0, "\(gate.kind) with \(gate.feature) off")
        #expect(!HomeFollowUpdatesRules.shows(off))
        #expect(HomeFollowUpdatesRules.visiblePending(events, allows: { $0 != gate.feature }).isEmpty)
        #expect(HomeFollowUpdatesRules.visiblePending(events, allows: everything).map(\.id) == [events[0].id])
        let on = HomeFollowUpdatesRules.data(records: records, events: events, allows: everything)
        #expect(on.rows.count == 1 && on.rows[0].eventIDs == [events[0].id], "\(gate.kind) with the switch back on")
        #expect(HomeFollowUpdatesRules.eventAllowed(gate.kind, allows: { $0 == gate.feature }))
        #expect(!HomeFollowUpdatesRules.eventAllowed(gate.kind, allows: { $0 != gate.feature }))
        var access = VodPageAvailability()
        access.follow = true; access.followPreferences = true; access.upcoming = true; access.followUpgrades = true
        let followOn = VodFollowListRules.rows(records: records, events: events, checking: [], errors: [:],
                                               availability: access, now: Self.date(0))
        #expect(followOn.first?.eventIDs == on.rows.first?.eventIDs)
        switch gate.feature {
        case .subscriptionPreferences: access.followPreferences = false
        case .subscriptionUpgrades: access.followUpgrades = false
        case .upcomingSubscriptions: access.upcoming = false
        case .seriesSubscriptions: access.follow = false
        default: Issue.record("Unexpected event gate")
        }
        let followOff = VodFollowListRules.rows(records: records, events: events, checking: [], errors: [:],
                                                availability: access, now: Self.date(0))
        #expect(followOff.allSatisfy { $0.eventIDs.isEmpty }, "the same gate removes the event on the follow page")
    }

    @Test func aFilteredEventIsNeitherShownNorMarkedAsReadWithTheRowOfItsSeries() {
        let records = [record(1, "星环战记")]  // l10n-ignore
        let kept = event(1, series: 1, .episodesAdded, [7], minutes: 2)
        let hidden = event(2, series: 1, .qualityUpgrade, upgrade: upgrade(episode: 7), minutes: 3)
        let data = HomeFollowUpdatesRules.data(records: records, events: [kept, hidden], allows: { $0 != .subscriptionUpgrades })
        #expect(data.rows.count == 1)
        #expect(data.rows[0].eventIDs == [kept.id], "the row's buttons mark only what the row shows")
    }

    // MARK: Texts

    @Test func theTextsOfTheFourEvents() {
        zh {
            #expect(HomeFollowUpdatesRules.eventText(kind: .firstAvailable, episodes: [1], upgrade: nil) == "已开播")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7], upgrade: nil) == "更新了第 7 集")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [8, 6, 7], upgrade: nil) == "更新了第 6–8 集")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [6, 8], upgrade: nil) == "更新了 2 集")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [6, 6, 7], upgrade: nil) == "更新了第 6–7 集")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .gapsFilled, episodes: [3], upgrade: nil) == "补上了第 3 集")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .gapsFilled, episodes: [3, 5], upgrade: nil) == "补上了 2 集")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .qualityUpgrade, episodes: [], upgrade: upgrade(episode: 4)) == "第 4 集有更清晰的线路（1080p）")  // l10n-ignore
            #expect(HomeFollowUpdatesRules.eventText(kind: .qualityUpgrade, episodes: [], upgrade: upgrade(episode: 2, height: 720)) == "第 2 集有更清晰的线路（720p）")  // l10n-ignore
        }
    }

    @Test func theOnePlusOneAndTheManyTextsAreDifferentSentences() {
        zh {
            let one = HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7], upgrade: nil)
            let run = HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7, 8], upgrade: nil)
            let count = HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7, 9], upgrade: nil)
            #expect(Set([one, run, count]).count == 3)
        }
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func everyTextIsTranslatedAndKeepsItsNumbers(language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let texts = [
                HomeFollowUpdatesRules.eventText(kind: .firstAvailable, episodes: [1], upgrade: nil),
                HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7], upgrade: nil),
                HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7, 8], upgrade: nil),
                HomeFollowUpdatesRules.eventText(kind: .episodesAdded, episodes: [7, 9], upgrade: nil),
                HomeFollowUpdatesRules.eventText(kind: .gapsFilled, episodes: [3], upgrade: nil),
                HomeFollowUpdatesRules.eventText(kind: .gapsFilled, episodes: [3, 5], upgrade: nil),
                HomeFollowUpdatesRules.eventText(kind: .qualityUpgrade, episodes: [], upgrade: upgrade(episode: 4)),
            ]
            for text in texts {
                #expect(!text.isEmpty, "\(language)")
                if ![.zhHans, .zhHant, .ja].contains(language) { #expect(text.range(of: "[\\u4E00-\\u9FFF]", options: .regularExpression) == nil, "\(language): \(text)") }
            }
            #expect(texts[6].contains("1080p") && texts[6].contains("4"), "\(language): \(texts[6])")
            #expect(texts[2].contains("7") && texts[2].contains("8"), "\(language): \(texts[2])")
        }
    }

    // MARK: Grouping, priority, order, limit

    @Test func oneRowPerSeriesWithTheEventOfTheHighestPriorityAndItsEpisodesMerged() {
        let records = [record(1, "星环战记"), record(2, "晴空物语"), record(3, "时轨之门")]  // l10n-ignore
        let events = [
            event(1, series: 1, .qualityUpgrade, upgrade: upgrade(episode: 3), minutes: 9),
            event(2, series: 1, .gapsFilled, [2], minutes: 8),
            event(3, series: 1, .episodesAdded, [5], minutes: 5),
            event(4, series: 1, .episodesAdded, [6], minutes: 6),
            event(5, series: 2, .gapsFilled, [1], minutes: 3),
            event(6, series: 2, .qualityUpgrade, upgrade: upgrade(episode: 2), minutes: 4),
            event(7, series: 3, .firstAvailable, [1], minutes: 1),
            event(8, series: 3, .episodesAdded, [1, 2], minutes: 2),
        ]
        let data = zh { HomeFollowUpdatesRules.data(records: records, events: events, allows: everything) }
        #expect(data.totalRows == 3 && data.rows.count == 3)
        zh {
            let byTitle = Dictionary(uniqueKeysWithValues: data.rows.map { ($0.title, $0) })
            #expect(byTitle["星环战记"]?.event == "更新了第 5–6 集", "added beats gaps and upgrades, and the episodes of both events join")  // l10n-ignore
            #expect(byTitle["晴空物语"]?.event == "补上了第 1 集", "gaps beat an upgrade")  // l10n-ignore
            #expect(byTitle["时轨之门"]?.event == "已开播", "first available beats added")  // l10n-ignore
            #expect(byTitle["星环战记"]?.eventIDs == [Self.id(101), Self.id(102), Self.id(103), Self.id(104)], "every event of the series")  // l10n-ignore
        }
    }

    @Test func rowsAreNewestFirstAtMostThreeAndTheTotalCountsAll() {
        let records = (1...5).map { record($0, "星环战记 \($0)") }  // l10n-ignore
        let events = (1...5).map { event($0, series: $0, .episodesAdded, [$0], minutes: $0 * 10) }
        let data = HomeFollowUpdatesRules.data(records: records, events: events, allows: everything)
        #expect(data.rows.map(\.id) == [Self.id(5), Self.id(4), Self.id(3)])
        #expect(data.totalRows == 5)
        let wide = HomeFollowUpdatesRules.data(records: records, events: events, allows: everything, limit: 10)
        #expect(wide.rows.count == 5 && wide.totalRows == 5)
    }

    @Test func eventsOfUnknownRecordsAndEventsWithNothingToSayAreDropped() {
        let records = [record(1, "星环战记")]  // l10n-ignore
        let events = [event(1, series: 2, .episodesAdded, [1]), event(2, series: 1, .episodesAdded, []), event(3, series: 1, .qualityUpgrade)]
        let data = HomeFollowUpdatesRules.data(records: records, events: events, allows: everything)
        #expect(data.rows.isEmpty && data.totalRows == 0)
        #expect(!HomeFollowUpdatesRules.shows(data) && !HomeFollowUpdatesRules.shows(nil))
    }

    // MARK: The episode of the button

    @Test func theButtonPlaysTheLowestUnwatchedEpisodeOfTheEvents() {
        let r = record(1, "星环战记", watchedThrough: 5)  // l10n-ignore
        let events = [event(1, series: 1, .episodesAdded, [4, 6, 7]), event(2, series: 1, .gapsFilled, [8])]
        #expect(HomeFollowUpdatesRules.episodeToPlay(record: r, events: events) == 6, "4 is watched")
        let data = HomeFollowUpdatesRules.data(records: [r], events: events, allows: everything)
        #expect(data.rows.first?.episode == 6)
    }

    @Test func whenEveryEpisodeIsWatchedTheNextOneIsPlayed() {
        let r = record(1, "星环战记", watchedThrough: 9)  // l10n-ignore
        #expect(HomeFollowUpdatesRules.episodeToPlay(record: r, events: [event(1, series: 1, .episodesAdded, [7, 8])]) == 10)
    }

    @Test func aSeriesWithOnlyAnUpgradePlaysTheUpgradedEpisode() {
        let r = record(1, "星环战记", watchedThrough: 3)  // l10n-ignore
        let events = [event(1, series: 1, .qualityUpgrade, upgrade: upgrade(episode: 4), minutes: 1), event(2, series: 1, .qualityUpgrade, upgrade: upgrade(episode: 9), minutes: 2)]
        #expect(HomeFollowUpdatesRules.episodeToPlay(record: r, events: events) == 9, "the newest upgrade")
        let mixed = events + [event(3, series: 1, .episodesAdded, [5], minutes: 3)]
        #expect(HomeFollowUpdatesRules.episodeToPlay(record: r, events: mixed) == 5, "an upgrade plays its episode only when it is alone")
    }

    // MARK: Notices

    @Test func theNoticeTextsGoThroughTheOneTableOfFollowErrors() {
        zh {
            for error in [VodFollowError.invalidInput, .notFound, .ambiguous, .noSources, .unavailable, .stale, .storage, .conflict, .limit] {
                let message = VodFollowListRules.message(for: error) ?? ""
                #expect(HomeFollowUpdatesRules.noticeText(.readFailed(error)) == "无法读取剧集更新。" + message, "\(error)")  // l10n-ignore
                #expect(HomeFollowUpdatesRules.noticeText(.acknowledgeFailed(error, [Self.id(1)])) == "无法忽略这条更新。" + message, "\(error)")  // l10n-ignore
            }
            #expect(HomeFollowUpdatesRules.noticeText(.readFailed(.disabled)) == nil)
        }
    }

    @Test func aFailedDismissalKeepsTheRowsAndTellsSoWhileItsEventsArePending() {
        let records = [record(1, "星环战记")]  // l10n-ignore
        let events = [event(1, series: 1, .episodesAdded, [7])]
        let data = HomeFollowUpdatesRules.data(records: records, events: events, allows: everything)
        let told = HomeFollowUpdatesRules.data(data, afterFailedAcknowledge: (.storage, [events[0].id]), pending: events)
        #expect(told.rows == data.rows && told.notice == .acknowledgeFailed(.storage, [events[0].id]))
        #expect(HomeFollowUpdatesRules.shows(told))
        // The events are gone (played elsewhere, or dismissed at the follow list): the old failure is not told.
        let gone = HomeFollowUpdatesRules.data(data, afterFailedAcknowledge: (.storage, [Self.id(555)]), pending: events)
        #expect(gone.notice == nil)
        #expect(HomeFollowUpdatesRules.data(data, afterFailedAcknowledge: nil, pending: events).notice == nil)
    }

    @Test func onlyDismissalOfAnAffectedEventClearsTheFailureNotice() {
        let ids: Set<UUID> = [Self.id(101), Self.id(102)]
        let failure = (error: VodFollowError.storage, ids: ids)
        let other = HomeFollowUpdatesRules.failureAfterAcknowledge(failure, acknowledged: [Self.id(103)])
        #expect(other?.error == .storage && other?.ids == ids)
        #expect(HomeFollowUpdatesRules.failureAfterAcknowledge(failure, acknowledged: [])?.ids == ids)
        #expect(HomeFollowUpdatesRules.failureAfterAcknowledge(failure, acknowledged: [Self.id(101), Self.id(103)]) == nil)
    }

    @Test func aFailedReadShowsOnlyTheNoticeAndADismissedOneStaysGoneUntilTheDataChanges() {
        let failed = HomeFollowUpdatesRules.data(afterFailedRead: VodFollowError.storage, revision: 3, hiddenAt: nil)
        #expect(failed?.rows.isEmpty == true && failed?.notice == .readFailed(.storage))
        #expect(HomeFollowUpdatesRules.shows(failed))
        #expect(HomeFollowUpdatesRules.data(afterFailedRead: VodFollowError.storage, revision: 3, hiddenAt: 3) == nil, "dismissed at this revision")
        #expect(HomeFollowUpdatesRules.data(afterFailedRead: VodFollowError.storage, revision: 4, hiddenAt: 3)?.notice == .readFailed(.storage), "the data changed")
        #expect(HomeFollowUpdatesRules.data(afterFailedRead: VodFollowError.disabled, revision: 1, hiddenAt: nil) == nil)
        struct Other: Error {}
        #expect(HomeFollowUpdatesRules.data(afterFailedRead: Other(), revision: 1, hiddenAt: nil)?.notice == .readFailed(.storage))
    }

    // MARK: Gate and fixtures never build the back end

    private func session(_ folder: URL, preferences: FlayerPreferencesStore) -> FlayerSession {
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"), drives: RemoteDriveRegistry())
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")), library: library)
        let session = FlayerSession(controller: controller)
        preferences.attach(to: session)
        return session
    }

    private func preferences(_ folder: URL, master: Bool = true, follow: Bool = true) throws -> FlayerPreferencesStore {
        let store = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        store.value.vodEnabled = master
        if follow { try store.setVodFeature(.seriesSubscriptions, enabled: true) }
        return store
    }

    private func host<V: View>(_ view: V, width: CGFloat = 900) {
        let hosting = NSHostingView(rootView: view.frame(width: width, height: 400).flayerTextScaleRoot().flayerHostedRoot())
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        hosting.layoutSubtreeIfNeeded()
    }

    enum Off: CaseIterable { case follow, master }

    @Test(arguments: Off.allCases)
    func withTheFollowSwitchOrTheMasterOffTheBlockIsAbsentAndNothingIsBuilt(off: Off) throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-gate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder, master: off != .master, follow: off != .follow)
        // With the switch on the same configuration does allow the block (the switch is what the test turns).
        #expect(prefs.value.allowsVod(.seriesSubscriptions) == false)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        host(HomeFollowUpdatesLive(session: s))
        #expect(!s.hasVodLoaded, "switch \(off): the block never builds the 影视 store")  // l10n-ignore
        // The control: with both switches on the very same block does build the store, so the switch is what kept it away.
        let onFolder = try ArtworkTestSupport.scratchFolder("home-follow-gate-on")
        defer { try? FileManager.default.removeItem(at: onFolder) }
        let on = try preferences(onFolder)
        #expect(on.value.allowsVod(.seriesSubscriptions))
        let live = session(onFolder, preferences: on)
        defer { withExtendedLifetime(on) {} }
        host(HomeFollowUpdatesLive(session: live))
        #expect(live.hasVodLoaded, "with the switches on the block reads the follow centre")
    }

    @Test func aFixtureDrawsWithoutBuildingTheStoreAndEveryRowIsLaidOut() throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-fixture")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder, master: false, follow: false)   // the fixture needs no switch: it reads nothing
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        s.snapshotFollowUpdates = FlayerRenderSurfaces.shellHomeFollowRows(count: 5)
        #expect(s.snapshotFollowUpdates?.rows.count == 3 && s.snapshotFollowUpdates?.totalRows == 5)
        for width: CGFloat in [1180, 520] {
            host(HomeFollowUpdatesLive(session: s), width: width)
        }
        s.bindFollowNotificationOpened()
        #expect(!s.hasVodLoaded && !s.hasCinemaLoaded && s.offlineIfLoaded == nil, "a fixture builds no back-end object")
        s.slots.removeAll()
        #expect(s.snapshotFollowUpdates == nil, "the fixture goes with the slots")
    }

    @Test(arguments: [false, true])
    func aVisibleScrollViewActuallyReachesTheBlock(flipped: Bool) {
        final class Flipped: NSView { override var isFlipped: Bool { true } }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        let bounds = NSRect(x: 0, y: 0, width: 500, height: 1000)
        let document = flipped ? Flipped(frame: bounds) : NSView(frame: bounds)
        scroll.documentView = document
        let clip = scroll.contentView
        // The block: 100 high, its top 600 below the top of the page.
        let block = NSView(frame: NSRect(x: 0, y: flipped ? 600 : 300, width: 500, height: 100))
        document.addSubview(block)
        let first = NSView(frame: NSRect(x: 0, y: flipped ? 20 : 880, width: 500, height: 100))
        document.addSubview(first)
        for start in [CGFloat(0), 440, 800] {
            clip.scroll(to: NSPoint(x: 0, y: start))
            HomeFollowScrollTarget.scroll(clip, to: block)
            let above = flipped ? block.frame.minY - clip.bounds.minY : clip.bounds.maxY - block.frame.maxY
            #expect(above == RoomMetrics.pageTop, "from \(start): the title stands under the top row")
        }
        // A block at the head of the page asks for no more than its top.
        HomeFollowScrollTarget.scroll(clip, to: first)
        #expect(clip.bounds.minY == (flipped ? 0 : 800))
    }

    // MARK: The click on a system notification (app-shell 5.12)

    private final class Opened: VodFollowNotifying {
        var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)?
        func authorization() async -> VodFollowNotificationAuthorization { .authorized }
        func requestAuthorization() async throws -> VodFollowNotificationAuthorization { .authorized }
        func post(_ event: VodFollowEvent, title: String) async throws {}
    }

    @Test func aClickGoesToTheHomePageAsksTheBlockToScrollAndClosesAnOverlayOnlyWhileNothingPlays() throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-click")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        s.ui.navigation.select(.drives)
        s.ui.homeScrollOffsets[.home] = 480
        s.ui.overlay = .palette
        let before = s.homeFollowScrollRequest.serial
        s.showFollowUpdatesFromNotification()
        #expect(s.ui.navigation.route == HomeRoute.root(of: .home))
        #expect(s.ui.homeScrollOffsets[.home] == nil)
        #expect(s.ui.overlay == .none, "nothing plays: the panel over the home page is closed")
        #expect(s.homeFollowScrollRequest.serial == before + 1, "a home page that is already on screen is asked to scroll")

        // Supply only an in-memory media state; no media file, engine or window is opened.
        s.model.media = FlayerMediaInfo(title: "时轨之门", engine: .mpv, renderer: "Fixture")  // l10n-ignore
        s.model.phase = .playing
        try #require(s.hasMedia)
        s.ui.navigation.select(.drives)
        s.ui.overlay = .palette
        s.showFollowUpdatesFromNotification()
        #expect(s.ui.navigation.route == HomeRoute.root(of: .home))
        #expect(s.ui.overlay == .palette, "with media loaded the playback overlay stays open")
    }

    @Test func theBindingIsOnlyMadeWhileTheFollowSwitchIsOnAndNothingIsBuiltOtherwise() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-bind")
        defer { try? FileManager.default.removeItem(at: folder) }
        for (master, follow) in [(true, false), (false, true), (false, false)] {
            let prefs = try preferences(folder, master: master, follow: follow)
            let s = session(folder, preferences: prefs)
            defer { withExtendedLifetime(prefs) {} }
            s.followNotifier = Opened()
            s.startFollowLaunch()
            await s.followLaunchTask?.value
            #expect(!s.hasVodLoaded, "master \(master), follow \(follow): nothing is built or bound")
        }
        let prefs = try preferences(folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        s.followNotifier = Opened()
        s.startFollowLaunch()
        await s.followLaunchTask?.value
        #expect(s.hasVodLoaded && s.vod.discovery.onNotificationOpened != nil)
        s.ui.navigation.select(.recents)
        s.vod.discovery.onNotificationOpened?(UUID())
        #expect(s.ui.navigation.route == HomeRoute.root(of: .home))
        prefs.value.vodEnabled = false
        s.ui.navigation.select(.recents)
        s.vod.discovery.onNotificationOpened?(UUID())
        #expect(s.ui.navigation.route == HomeRoute.root(of: .recents))
    }

    private func seedEpisodeEvents(in folder: URL, includeAnotherSeries: Bool = false) async throws -> VodFollowRecord {
        @MainActor final class Listing { var episodes: Set<Int> = [1] }
        let listing = Listing()
        // Seed the file used by the actual session, without a catalog, real provider, or notification service.
        let database = folder.appendingPathComponent("library.sqlite").appendingPathExtension("vod-follow.sqlite")
        let seed = VodDiscoveryCenter(
            file: database, master: { true },
            lookup: { row, _, _ in
                let episodes = listing.episodes
                let selection = VodLineSelection(sourceID: row.id, vodID: "a", lineName: "A", lineIndex: 0)
                return .init(lines: [.init(selection: selection, episodes: episodes, aligned: episodes, height: nil)])
            },
            charts: { _, _ in [] }, scheduling: false)
        try seed.setEnabled(.subscriptions, true)
        let followed = try seed.subscribe(title: VodFollowSamples.second)
        var ids = [followed.id]
        if includeAnotherSeries { ids.append(try seed.subscribe(title: VodFollowSamples.first).id) }
        for id in ids {
            _ = try await seed.checkNow(id)
            try seed.markWatched(1, for: id)
        }
        let initial = try seed.pendingEvents()
        #expect(initial.count == ids.count && initial.allSatisfy { $0.kind == .firstAvailable })
        try seed.acknowledgeEvents(Set(initial.map(\.id)))
        listing.episodes = [1, 2]
        for id in ids { _ = try await seed.checkNow(id) }
        let updates = try seed.pendingEvents()
        #expect(updates.count == ids.count && updates.allSatisfy { $0.kind == .episodesAdded && $0.episodes == [2] })
        return followed
    }

    @Test func aClickDoesNotMarkTheEventAsRead() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-unread")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let followed = try await seedEpisodeEvents(in: folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        let notifier = Opened()
        s.followNotifier = notifier
        s.startFollowLaunch()
        await s.followLaunchTask?.value
        let center = s.vod.discovery
        try center.setSystemNotificationsEnabled(true)
        let opened = try #require(notifier.onNotificationOpened)
        let pending = try center.pendingEvents()
        let event = try #require(pending.first { $0.subscriptionID == followed.id })
        host(HomeFollowUpdatesLive(session: s))
        s.ui.navigation.select(.drives)
        s.ui.homeScrollOffsets[.home] = 480
        let before = s.homeFollowScrollRequest.serial
        opened(event.id)
        #expect(s.ui.navigation.route == HomeRoute.root(of: .home))
        #expect(s.ui.homeScrollOffsets[.home] == nil && s.homeFollowScrollRequest.serial == before + 1)
        #expect(try center.pendingEvents().map(\.id) == pending.map(\.id), "a click is not a dismissal")
        try center.acknowledgeEvents([event.id])
        s.ui.navigation.select(.drives)
        opened(event.id)
        #expect(s.ui.navigation.route == HomeRoute.root(of: .drives), "a consumed notification cannot navigate")
        #expect(s.homeFollowScrollRequest.serial == before + 1)
    }

    enum CrossPageAction: CaseIterable { case homeDismiss, followDismiss, homePlay, followPlay, followMarkWatched }

    @Test(arguments: CrossPageAction.allCases)
    func oneActionConsumesTheSameUpdateOnBothPagesAndLeavesTheOtherSeries(_ action: CrossPageAction) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-roundtrip")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let followed = try await seedEpisodeEvents(in: folder, includeAnotherSeries: true)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        let discovery = s.vod.discovery
        let access = VodPageAvailability(prefs.value)
        let allows: (VodFeature) -> Bool = { prefs.value.allowsVod($0) }
        func home() throws -> HomeFollowUpdatesData {
            HomeFollowUpdatesRules.data(records: try discovery.list(), events: try discovery.pendingEvents(), allows: allows)
        }
        func follow() -> VodFollowListData {
            VodFollowListLive.snapshot(discovery: discovery, availability: access, noSources: true)
        }
        host(HomeFollowUpdatesLive(session: s))
        host(VodFollowListLive(session: s))
        let h = try #require(try home().rows.first { $0.id == followed.id })
        let f = try #require(follow().rows.first { $0.id == followed.id })
        let other = try #require(try home().rows.first { $0.id != followed.id })
        #expect(!h.eventIDs.isEmpty && h.eventIDs == f.eventIDs && f.group == .updated)
        #expect(h.episode == 2 && f.playEpisode == 2)
        let before = discovery.revision
        switch action {
        case .homeDismiss, .followDismiss:
            let ids = action == .homeDismiss ? h.eventIDs : f.eventIDs
            let marked = try VodFollowListRules.acknowledgeVisible(ids, in: discovery, allows: allows)
            #expect(marked == h.eventIDs)
        case .homePlay, .followPlay:
            let followEpisode = try #require(f.playEpisode)
            let episode = action == .homePlay ? h.episode : followEpisode
            let r = Recorder()
            r.matches = [vodTitle(f.title)]
            var flow = steps(r)
            flow.acknowledge = VodFollowPlayback.Steps.live(session: s).acknowledge
            s.playFollowedEpisode(subscriptionID: f.id, episode: episode,
                                  acknowledging: action == .homePlay ? h.eventIDs : f.eventIDs, steps: flow)
            await s.followPlaybackTaskForTesting?.value
            #expect(r.played.map { $0.1 } == [2])
        case .followMarkWatched:
            try VodFollowListRules.markWatched(2, row: f, in: discovery, availability: access)
            let record = try #require(try discovery.list().first { $0.id == f.id })
            #expect(record.hasWatched(2))
        }
        #expect(discovery.revision > before, "both live views observe this revision")
        #expect(try home().rows.map(\.id) == [other.id])
        #expect(follow().rows.first { $0.id == f.id }?.eventIDs.isEmpty == true)
        #expect(follow().rows.first { $0.id == other.id }?.eventIDs == other.eventIDs)
        #expect(Set(try discovery.pendingEvents().map(\.id)) == other.eventIDs)
        let stale = Recorder()
        stale.matches = [vodTitle(f.title)]
        s.playFollowedEpisode(subscriptionID: f.id, episode: 2, acknowledging: h.eventIDs, steps: steps(stale))
        await s.followPlaybackTaskForTesting?.value
        #expect(stale.searched.isEmpty && stale.played.isEmpty && stale.acknowledged.isEmpty)
    }

    // MARK: 播放第 %@ 集 (app-shell 5.6)

    private final class Recorder {
        var acknowledged: [Set<UUID>] = []
        var played: [(String, Int)] = []
        var presented = 0
        var searched: [String] = []
        var moved = false
        var matches: [VodTitle] = []
    }

    private func steps(_ r: Recorder) -> VodFollowPlayback.Steps {
        VodFollowPlayback.Steps(
            acknowledge: { r.acknowledged.append($0) }, presentSearch: { r.presented += 1 }, search: { r.searched.append($0) },
            userMovedAway: { _ in r.moved }, matches: { _ in r.matches }, openDetail: { $0 }, play: { title, episode in r.played.append((title.title, episode)); return true })
    }

    private func vodTitle(_ name: String) -> VodTitle { VodTitle(id: "m:\(name)", titleKey: "k-\(name)", title: name, year: nil, offers: []) }

    @Test(arguments: [0, 1, 2])
    func theFlowOpensAnEpisodeOnlyWhenExactlyOneTitleMatches(matching: Int) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-play")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        let r = Recorder()
        r.matches = (0..<matching).map { vodTitle("星环战记 \($0)") }  // l10n-ignore
        let ids: Set<UUID> = [Self.id(101), Self.id(102)]
        s.playFollowedEpisode(record(1, "星环战记"), episode: 7, acknowledging: ids, steps: steps(r))  // l10n-ignore
        await s.followPlaybackTaskForTesting?.value
        #expect(r.acknowledged == (matching == 1 ? [ids] : []), "only opening one title consumes its events")
        #expect(r.presented == 1 && r.searched == ["星环战记"])  // l10n-ignore
        #expect(r.played.count == (matching == 1 ? 1 : 0), "matches: \(matching)")
        if matching == 1 { #expect(r.played.first?.1 == 7) }
    }

    @Test func aFlowThatTheUserLeftDoesNotOpenAnything() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-away")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        let r = Recorder()
        r.matches = [vodTitle("星环战记")]  // l10n-ignore
        r.moved = true
        s.playFollowedEpisode(record(1, "星环战记"), episode: 7, acknowledging: [], steps: steps(r))  // l10n-ignore
        await s.followPlaybackTaskForTesting?.value
        #expect(r.played.isEmpty)
    }

    @Test func aNewFlowWithTheSameTitleCancelsAnOldFlowAlreadySearching() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-replace-after-search")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        let title = "星环战记"  // l10n-ignore
        let first = Recorder(), second = Recorder()
        first.matches = [vodTitle(title)]
        second.matches = first.matches
        let replacement = record(2, title)
        let nextSteps = steps(second)
        var detailOpens = 0
        var nextTask: Task<Void, Never>?
        var oldSteps = steps(first)
        oldSteps.openDetail = { match in detailOpens += 1; return match }
        oldSteps.search = { query in
            first.searched.append(query)
            // Simulate the second click during the first search, without racing a clock.
            s.playFollowedEpisode(replacement, episode: 8, acknowledging: [], steps: nextSteps)
            nextTask = s.followPlaybackTaskForTesting
        }
        s.playFollowedEpisode(record(1, title), episode: 7, acknowledging: [], steps: oldSteps)
        let oldTask = try #require(s.followPlaybackTaskForTesting)
        await oldTask.value
        let replacementTask = try #require(nextTask)
        await replacementTask.value
        #expect(first.searched == [title] && second.searched == [title])
        #expect(detailOpens == 0 && first.played.isEmpty, "cancelled after searching, before opening a detail or an episode")
        #expect(second.played.count == 1 && second.played.first?.1 == 8)
    }

    @Test func aNewFlowCancelsTheOldOne() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("home-follow-replace")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = try preferences(folder)
        let s = session(folder, preferences: prefs)
        defer { withExtendedLifetime(prefs) {} }
        let first = Recorder(), second = Recorder()
        second.matches = [vodTitle("晴空物语")]  // l10n-ignore
        s.playFollowedEpisode(record(1, "星环战记"), episode: 7, acknowledging: [], steps: steps(first))  // l10n-ignore
        let oldTask = s.followPlaybackTaskForTesting
        s.playFollowedEpisode(record(2, "晴空物语"), episode: 1, acknowledging: [], steps: steps(second))  // l10n-ignore
        await oldTask?.value
        await s.followPlaybackTaskForTesting?.value
        #expect(first.played.isEmpty && first.searched.isEmpty, "cancelled before its first step")
        #expect(second.played.count == 1)
    }
}
