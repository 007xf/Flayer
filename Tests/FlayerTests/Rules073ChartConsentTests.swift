import AppKit
import Foundation
import os
import SwiftUI
import Testing
@testable import Flayer

private final class Rules073MemoryCredentials: TranslationCredentialStoring {
    private let tokens = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    func token(for account: String) throws -> String? { tokens.withLock { $0[account] } }
    func setToken(_ token: String?, for account: String) throws {
        tokens.withLock { $0[account] = token }
    }
}

private final class Rules073PausingClock: ArtworkClock {
    private struct State {
        var current: Date
        var sleeper: CheckedContinuation<Void, Never>?
        var isSleeping = false
        var released = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        state = OSAllocatedUnfairLock(initialState: State(current: start))
    }

    func now() -> Date { state.withLock { $0.current } }

    var isSleeping: Bool { state.withLock { $0.isSleeping } }

    func sleep(until date: Date) async throws {
        await withCheckedContinuation { cont in
            let resumeNow: Bool = state.withLock { s in
                s.current = max(s.current, date)
                if s.released { return true }
                s.isSleeping = true
                s.sleeper = cont
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    func releaseSleep() {
        let sleeper: CheckedContinuation<Void, Never>? = state.withLock { s in
            s.released = true
            s.isSleeping = false
            let c = s.sleeper
            s.sleeper = nil
            return c
        }
        sleeper?.resume()
    }
}

private actor Rules073ChartTransport: ArtworkTransport {
    var requests: [ArtworkHTTPRequest] = []
    private var gates: [CheckedContinuation<Void, Never>] = []
    private var pausedOnTMDB = false
    private var failingPaths: Set<String> = []
    private var bangumiBodies: [String: Data] = [:]

    func pauseNextTMDB() { pausedOnTMDB = true }

    func isTMDBPaused() -> Bool { !gates.isEmpty }

    func releaseTMDB() {
        pausedOnTMDB = false
        let waiting = gates
        gates.removeAll()
        for c in waiting { c.resume() }
    }

    func setFailingPaths(_ paths: Set<String>) { failingPaths = paths }
    func setBangumiBodies(_ bodies: [String: Data]) { bangumiBodies = bodies }

    func counts() -> (bangumi: Int, tmdb: Int) {
        let bangumi = requests.filter { $0.service == .bangumi }.count
        let tmdb = requests.filter { $0.service == .tmdb }.count
        return (bangumi, tmdb)
    }

    func resetCounts() { requests.removeAll() }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        requests.append(request)
        if failingPaths.contains(request.url.path) {
            return .init(status: 500, body: Data())
        }
        if request.service == .bangumi, let body = bangumiBodies[request.url.path] { return .init(status: 200, body: body) }
        if request.service == .tmdb, pausedOnTMDB {
            await withCheckedContinuation { cont in
                if pausedOnTMDB {
                    gates.append(cont)
                } else {
                    cont.resume()
                }
            }
        }
        switch (request.service, request.url.path) {
        case (.bangumi, "/calendar"):
            return .init(status: 200, body: Self.bangumiCalendar)
        case (.bangumi, "/v0/search/subjects"):
            return .init(status: 200, body: Self.bangumiPopular)
        case (.tmdb, "/3/trending/movie/week"):
            return .init(status: 200, body: Self.tmdbMovies)
        case (.tmdb, "/3/discover/tv"):
            let query = request.url.query ?? ""
            return .init(status: 200, body: query.contains("with_genres") ? Self.tmdbVariety : Self.tmdbTV)
        default:
            return .init(status: 404, body: Data())
        }
    }

    static let bangumiCalendar: Data = {
        let days = (1...7).map { day -> [String: Any] in
            ["weekday": ["id": day], "items": [[
                "id": 100 + day, "name": "时轨之门", "name_cn": "时轨之门", "type": 2, "air_date": "2024-04-01", // l10n-ignore
                "images": ["common": "https://lain.bgm.tv/pic/cover/c/cal-\(day).jpg"],
            ]]]
        }
        return try! JSONSerialization.data(withJSONObject: days)
    }()

    static let bangumiPopular: Data = try! JSONSerialization.data(withJSONObject: [
        "data": [[
            "id": 201, "name": "星环战记", "name_cn": "星环战记", "type": 2, "date": "2024-01-01", "rank": 1, // l10n-ignore
            "images": ["common": "https://lain.bgm.tv/pic/cover/c/pop-1.jpg"],
        ]],
    ])

    static let tmdbMovies: Data = try! JSONSerialization.data(withJSONObject: [
        "results": [[
            "id": 301, "title": "晴空物语", "original_title": "晴空物语", "release_date": "2024-06-01", // l10n-ignore
            "poster_path": "/movie-301.jpg", "vote_average": 8.4,
        ]],
    ])

    static let tmdbTV: Data = try! JSONSerialization.data(withJSONObject: [
        "results": [[
            "id": 401, "name": "雾港的回声", "original_name": "雾港的回声", "first_air_date": "2024-05-01", // l10n-ignore
            "poster_path": "/tv-401.jpg", "vote_average": 8.1,
        ]],
    ])

    static let tmdbVariety: Data = try! JSONSerialization.data(withJSONObject: [
        "results": [[
            "id": 501, "name": "晴空物语 第二季", "original_name": "晴空物语 第二季", "first_air_date": "2024-07-01", // l10n-ignore
            "poster_path": "/var-501.jpg", "vote_average": 7.9,
        ]],
    ])
}

@MainActor
@Suite("Rules 073 D3: TMDB charts require online poster consent", .serialized)
struct Rules073ChartConsentTests {
    @MainActor private final class Frames { var values: [String: CGRect] = [:] }

    private static func makeRuntimeTMDBKeys(includeKey: Bool = true) throws -> MetadataKeyLookup {
        let creds = Rules073MemoryCredentials()
        if includeKey {
            // Built at runtime so no key-shaped literal appears in the tree.
            let runtimeKey = String(repeating: "a", count: 32)
            try creds.setToken(runtimeKey, for: MetadataKeyLookup.tmdbAccount)
        }
        return MetadataKeyLookup(store: MetadataCredentialStore(creds), bundleResource: { nil }, isolated: false)
    }

    private static func makePosterCounter(jpeg: Data) -> (cache: VodPosterCache, counts: () -> (bangumi: Int, tmdb: Int, all: [URL]), reset: () -> Void) {
        let seen = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let cache = VodPosterCache { request in
            if let url = request.url { seen.withLock { $0.append(url) } }
            return jpeg
        }
        return (
            cache,
            {
                let urls = seen.withLock { $0 }
                let bangumi = urls.filter { $0.host?.lowercased() == ArtworkService.bangumi.imageHost }.count
                let tmdb = urls.filter { $0.host?.lowercased() == ArtworkService.tmdb.imageHost }.count
                return (bangumi, tmdb, urls)
            },
            { seen.withLock { $0.removeAll() } }
        )
    }

    private func makeSession(
        prefsJSON: String? = nil,
        includeTMDBKey: Bool = true,
        animeOnly: Bool = false
    ) throws -> (
        session: FlayerSession,
        prefs: FlayerPreferencesStore,
        transport: Rules073ChartTransport,
        clock: FakeArtworkClock,
        folder: URL
    ) {
        let folder = try ArtworkTestSupport.scratchFolder("rules073-d3")
        let prefsURL = folder.appendingPathComponent("prefs.json")
        if let prefsJSON {
            try Data(prefsJSON.utf8).write(to: prefsURL)
        }
        let prefs = FlayerPreferencesStore(fileURL: prefsURL, mediaServerTokens: MemoryMediaServerTokenStore())
        if prefsJSON == nil {
            prefs.value.vodEnabled = true
            prefs.value.setVodOptIn(.homeRankings, to: true)
        }
        let source = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        if prefs.value.vodSources.isEmpty {
            prefs.value.vodSources = [source]
        }
        prefs.value.vodSupply.options.animeOnlyCharts = animeOnly

        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let playlist = PlaylistStore(fileURL: folder.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: playlist, library: library
        )
        let session = FlayerSession(controller: controller)
        session.attachedPreferences = prefs
        let transport = Rules073ChartTransport()
        let clock = FakeArtworkClock()
        let queue = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: 0)
        session.vod.chartQueue = queue
        session.vod.chartKeyLookup = try Self.makeRuntimeTMDBKeys(includeKey: includeTMDBKey)
        return (session, prefs, transport, clock, folder)
    }

    private func waitBounded(timeout: Duration = .seconds(30), until condition: () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var misses = 0
        while true {
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            await Task.yield()
            if await condition() { return true }
            let now = clock.now
            if Task.isCancelled || now >= deadline { return false }
            misses += 1
            if misses >= 8 {
                try? await clock.sleep(for: min(.milliseconds(5), deadline - now))
            }
        }
    }

    private func pump(host: NSHostingView<some View>, timeout: Duration = .seconds(30), until condition: () async -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var misses = 0
        while true {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            await Task.yield()
            if await condition() { return true }
            let now = clock.now
            if Task.isCancelled || now >= deadline { return false }
            misses += 1
            if misses >= 8 {
                try? await clock.sleep(for: min(.milliseconds(5), deadline - now))
            }
        }
    }

    private func pumpSteps(host: NSHostingView<some View>, steps: Int) async {
        for _ in 0..<steps {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            await Task.yield()
        }
        host.layoutSubtreeIfNeeded()
        _ = RunLoop.main.run(mode: .default, before: .distantPast)
    }

    private func mountLiveCharts(
        session: FlayerSession,
        posterCache: VodPosterCache
    ) -> (window: NSWindow, host: NSHostingView<AnyView>, frames: Frames) {
        _ = NSApplication.shared
        let frames = Frames()
        let root = AnyView(
            VodChartsLive(session: session)
                .frame(width: 960, height: 1400, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .environment(\.vodPosterCache, posterCache)
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
        )
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 1400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        return (window, host, frames)
    }

    @Test(arguments: [0, 1])
    func legacy070PreferencesDecodeToBangumiOnlyUntilAgreedThenToggleOffAndBackOn(_ noticeVersion: Int) async throws {
        let json = """
        {
          "version": 1,
          "vodEnabled": true,
          "vodFeatures": ["homeRankings"],
          "onlinePosterMatching": true,
          "onlinePosterNoticeVersion": \(noticeVersion),
          "onlinePosterNoticeDismissed": \(noticeVersion == 1 ? "true" : "false")
        }
        """
        let rig = try makeSession(prefsJSON: json)
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        #expect(rig.prefs.value.allowsVod(.homeRankings))
        #expect(rig.prefs.value.onlinePosterMatching)
        #expect(!rig.prefs.value.allowsOnlinePosterMatching)
        #expect(rig.prefs.value.awaitsOnlinePosterAnswer)
        #expect(VodChartsRules.tmdbConsent(for: rig.prefs.value) == .awaitsHomeNotice)

        let posterRig = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 1))
        let mounted = mountLiveCharts(session: rig.session, posterCache: posterRig.cache)
        defer { withExtendedLifetime(mounted.window) {} }

        // 1. Before agreeing: ONLY Bangumi API + Bangumi posters; ZERO TMDB API or poster requests; Home notice caption shown.
        let bangumiLoaded = await pump(host: mounted.host) {
            mounted.frames.values["vod.chart.shelf.calendar"] != nil
                && mounted.frames.values["vod.chart.shelf.popular"] != nil
                && posterRig.counts().bangumi >= 2
        }
        #expect(bangumiLoaded)
        let beforeAgree = await rig.transport.counts()
        #expect(beforeAgree.bangumi == 2 && beforeAgree.tmdb == 0)
        #expect(posterRig.counts().bangumi >= 2 && posterRig.counts().tmdb == 0)
        #expect(mounted.frames.values["vod.chart.shelf.movies"] == nil)
        #expect(mounted.frames.values["vod.chart.shelf.tvSeries"] == nil)
        #expect(mounted.frames.values["vod.chart.shelf.variety"] == nil)
        #expect(mounted.frames.values["vod.chart.tmdbConsent"] != nil)
        #expect(mounted.frames.values["vod.chart.notice"] == nil)

        // 2. After agreeing while page stays open (no restart): all 5 shelves + TMDB posters load; consent caption gone.
        mounted.frames.values.removeAll()
        rig.prefs.keepOnlinePosterMatching()
        let allLoaded = await pump(host: mounted.host) {
            mounted.frames.values["vod.chart.shelf.movies"] != nil
                && mounted.frames.values["vod.chart.shelf.tvSeries"] != nil
                && mounted.frames.values["vod.chart.shelf.variety"] != nil
                && posterRig.counts().tmdb >= 3
        }
        #expect(allLoaded)
        let afterAgree = await rig.transport.counts()
        #expect(afterAgree.tmdb == 3)
        #expect(posterRig.counts().tmdb >= 3)
        #expect(mounted.frames.values["vod.chart.tmdbConsent"] == nil)

        // Capture a cached TMDB entry before withdrawing consent.
        let cachedMovie = try #require(try await rig.session.vod.discovery.chart(.movies).entries.first)
        #expect(try rig.session.vod.discovery.searchTitle(for: cachedMovie, from: .movies) == cachedMovie.title)

        // 3. Switch matching off in settings while page stays open: TMDB shelves disappear, cached TMDB rows rejected, zero new TMDB requests.
        await rig.transport.resetCounts()
        posterRig.reset()
        mounted.frames.values.removeAll()
        rig.prefs.setOnlinePosterMatching(false)
        let tmdbGone = await pump(host: mounted.host) {
            mounted.frames.values["vod.chart.shelf.calendar"] != nil
                && mounted.frames.values["vod.chart.tmdbConsent"] != nil
        }
        #expect(tmdbGone)
        let afterOff = await rig.transport.counts()
        #expect(afterOff.tmdb == 0)
        #expect(posterRig.counts().tmdb == 0)
        #expect(mounted.frames.values["vod.chart.shelf.calendar"] != nil)
        #expect(mounted.frames.values["vod.chart.shelf.popular"] != nil)
        #expect(mounted.frames.values["vod.chart.shelf.movies"] == nil)
        #expect(mounted.frames.values["vod.chart.shelf.tvSeries"] == nil)
        #expect(mounted.frames.values["vod.chart.shelf.variety"] == nil)
        // Cached TMDB rows cannot be fetched or searched after consent withdrawal.
        for kind: VodChartKind in [.movies, .tvSeries, .variety] {
            await #expect(throws: VodChartConsentError.consentRequired) {
                _ = try await rig.session.vod.discovery.chart(kind)
            }
        }
        #expect(throws: VodChartConsentError.consentRequired) {
            _ = try rig.session.vod.discovery.searchTitle(for: cachedMovie, from: .movies)
        }
        #expect(await rig.transport.counts().tmdb == 0)

        // 4. Switch back on: TMDB charts and posters load again.
        mounted.frames.values.removeAll()
        rig.prefs.setOnlinePosterMatching(true)
        let backOn = await pump(host: mounted.host) {
            mounted.frames.values["vod.chart.shelf.movies"] != nil && posterRig.counts().tmdb >= 3
        }
        #expect(backOn)
        #expect(await rig.transport.counts().tmdb == 3)
        #expect(posterRig.counts().tmdb >= 3)
        #expect(mounted.frames.values["vod.chart.tmdbConsent"] == nil)
    }

    @Test func answeredOffAndMatchingOffNeverAnsweredAndAnimeOnlyAndNoTMDBKeyBehaveAsSpecified() async throws {
        // 1. Answered "off" on notice -> Bangumi only, Settings caption.
        let rigOff = try makeSession()
        defer {
            rigOff.session.vod.itemStore.close()
            rigOff.session.controller.library.close()
            try? FileManager.default.removeItem(at: rigOff.folder)
        }
        rigOff.prefs.turnOffOnlinePosterMatching()
        #expect(VodChartsRules.tmdbConsent(for: rigOff.prefs.value) == .disabledInSettings)
        var dataOff = VodChartsData(weekday: 3, today: 3, tmdbConsent: VodChartsRules.tmdbConsent(for: rigOff.prefs.value))
        #expect(VodChartsRules.tmdbConsentCaption(for: dataOff)
                == FL("电影、剧集和综艺榜单来自 TMDB，在设置里开启“在线匹配海报”后显示。"))
        let postersOff = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 2))
        let mOff = mountLiveCharts(session: rigOff.session, posterCache: postersOff.cache)
        defer { withExtendedLifetime(mOff.window) {} }
        let loadedOff = await pump(host: mOff.host) { mOff.frames.values["vod.chart.shelf.calendar"] != nil }
        #expect(loadedOff)
        #expect(await rigOff.transport.counts() == (bangumi: 2, tmdb: 0))
        #expect(postersOff.counts().tmdb == 0)

        // 2. Matching off AND notice never answered -> Home shows no notice, so caption points to Settings.
        let neverAnsweredJSON = """
        {
          "version": 1,
          "vodEnabled": true,
          "vodFeatures": ["homeRankings"],
          "onlinePosterMatching": false,
          "onlinePosterNoticeVersion": 0,
          "onlinePosterNoticeDismissed": false
        }
        """
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: Data(neverAnsweredJSON.utf8))
        #expect(!decoded.onlinePosterMatching && !decoded.awaitsOnlinePosterAnswer && !decoded.allowsOnlinePosterMatching)
        #expect(VodChartsRules.tmdbConsent(for: decoded) == .disabledInSettings)
        dataOff.tmdbConsent = VodChartsRules.tmdbConsent(for: decoded)
        #expect(VodChartsRules.tmdbConsentCaption(for: dataOff)
                == FL("电影、剧集和综艺榜单来自 TMDB，在设置里开启“在线匹配海报”后显示。"))
        // Home notice waiting caption when matching is on and notice unanswered.
        var dataAwait = dataOff
        dataAwait.tmdbConsent = .awaitsHomeNotice
        #expect(VodChartsRules.tmdbConsentCaption(for: dataAwait)
                == FL("电影、剧集和综艺榜单来自 TMDB，在首页的“在线匹配海报”提示里点“知道了”后显示。"))

        // 3. animeOnly on: only Bangumi, NO consent caption (even when consent is off).
        let rigAnime = try makeSession(animeOnly: true)
        defer {
            rigAnime.session.vod.itemStore.close()
            rigAnime.session.controller.library.close()
            try? FileManager.default.removeItem(at: rigAnime.folder)
        }
        dataAwait.animeOnly = true
        #expect(VodChartsRules.tmdbConsentCaption(for: dataAwait) == nil)
        let postersAnime = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 3))
        let mAnime = mountLiveCharts(session: rigAnime.session, posterCache: postersAnime.cache)
        defer { withExtendedLifetime(mAnime.window) {} }
        let loadedAnime = await pump(host: mAnime.host) { mAnime.frames.values["vod.chart.shelf.calendar"] != nil }
        #expect(loadedAnime)
        #expect(await rigAnime.transport.counts() == (bangumi: 2, tmdb: 0))
        #expect(postersAnime.counts().tmdb == 0)
        #expect(mAnime.frames.values["vod.chart.tmdbConsent"] == nil)

        // 4. Consent ON, no TMDB key: Bangumi loads as today, zero TMDB API requests, NO consent caption.
        let rigNoKey = try makeSession(includeTMDBKey: false)
        defer {
            rigNoKey.session.vod.itemStore.close()
            rigNoKey.session.controller.library.close()
            try? FileManager.default.removeItem(at: rigNoKey.folder)
        }
        rigNoKey.prefs.keepOnlinePosterMatching()
        let postersNoKey = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 4))
        let mNoKey = mountLiveCharts(session: rigNoKey.session, posterCache: postersNoKey.cache)
        defer { withExtendedLifetime(mNoKey.window) {} }
        let loadedNoKey = await pump(host: mNoKey.host) {
            mNoKey.frames.values["vod.chart.shelf.calendar"] != nil
                && mNoKey.frames.values["vod.chart.shelf.popular"] != nil
        }
        #expect(loadedNoKey)
        #expect(await rigNoKey.transport.counts() == (bangumi: 2, tmdb: 0))
        #expect(postersNoKey.counts().tmdb == 0)
        #expect(mNoKey.frames.values["vod.chart.tmdbConsent"] == nil)
        #expect(mNoKey.frames.values["vod.chart.notice"] == nil)
    }

    @Test func weekdayChangeAndSkeletonAndQueuedRequestNeverLeakTMDBWithoutConsent() async throws {
        // 1. Weekday reload in VodChartsState with allowsTMDB == false never republishes old TMDB shelves.
        let now = Date(timeIntervalSince1970: 1_797_206_400)
        let anime = VodChartEntry(id: 1, title: "时轨之门", originalTitle: "时轨之门", year: 2024, weekday: 3) // l10n-ignore
        let movie = VodChartEntry(id: 2, title: "晴空物语", originalTitle: "晴空物语", year: 2024, weekday: nil) // l10n-ignore
        var state = VodChartsState(today: 3, animeOnly: false, tmdbConsent: .allowed)
        let reqAll = VodChartsRequest(weekday: 3, animeOnly: false, allowsTMDB: true)
        state.begin(reqAll)
        state.publishAll(calendar: VodChartPage(entries: [anime], fetchedAt: now),
                         popular: VodChartPage(entries: [anime], fetchedAt: now),
                         movies: VodChartPage(entries: [movie], fetchedAt: now),
                         tvSeries: VodChartPage(entries: [movie], fetchedAt: now),
                         variety: VodChartPage(entries: [movie], fetchedAt: now),
                         for: reqAll, current: reqAll)
        #expect(state.data.hasMediaShelves)

        let weekdayWithoutConsent = reqAll.next(.weekday, day: 4, allowsTMDB: false)
        state.begin(weekdayWithoutConsent)
        state.publishAll(calendar: VodChartPage(entries: [anime], fetchedAt: now),
                         popular: VodChartPage(entries: [anime], fetchedAt: now),
                         movies: VodChartPage(entries: [movie], fetchedAt: now),
                         tvSeries: VodChartPage(entries: [movie], fetchedAt: now),
                         variety: VodChartPage(entries: [movie], fetchedAt: now),
                         for: weekdayWithoutConsent, current: weekdayWithoutConsent)
        #expect(state.data.movies == nil && state.data.tvSeries == nil && state.data.variety == nil)
        #expect(!state.data.hasMediaShelves && state.data.calendar?.count == 1)

        // 2. Skeleton without TMDB permission draws ONLY the two Bangumi shelves (no TMDB skeletons).
        for consent: VodChartsTMDBConsent in [.awaitsHomeNotice, .disabledInSettings] {
            var skeletonData = VodChartsData(weekday: 3, today: 3, animeOnly: false, tmdbConsent: consent, phase: .skeleton)
            skeletonData.narrow = false
            let frames = Frames()
            let view = VodChartsBody(data: skeletonData, now: now, posters: { _ in nil })
                .frame(width: 900, height: 1200, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
            _ = NSApplication.shared
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 900, height: 1200)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                _ = RunLoop.main.run(mode: .default, before: .distantPast)
            }
            withExtendedLifetime(window) {
                #expect(frames.values["vod.chart.shelf.calendar"] != nil)
                #expect(frames.values["vod.chart.shelf.popular"] != nil)
                #expect(frames.values["vod.chart.shelf.movies"] == nil)
                #expect(frames.values["vod.chart.shelf.tvSeries"] == nil)
                #expect(frames.values["vod.chart.shelf.variety"] == nil)
                #expect(frames.values["vod.chart.tmdbConsent"] != nil)
            }
        }

        // 3. Queued TMDB API request whose consent is revoked before leaving ArtworkRequestQueue is NOT sent.
        let rig = try makeSession()
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        rig.prefs.keepOnlinePosterMatching()
        let transport = Rules073ChartTransport()
        let pausingClock = Rules073PausingClock()
        defer { pausingClock.releaseSleep() }
        // Spacing = 10s so second TMDB request waits inside ArtworkRequestQueue; while waiting, revoke consent!
        let spacedQueue = ArtworkRequestQueue(transport: transport, clock: pausingClock, minimumInterval: 10, tmdbMinimumInterval: 10)
        rig.session.vod.chartQueue = spacedQueue
        let discovery = rig.session.vod.discovery
        // First TMDB request consumes the immediate slot; next TMDB request waits 10s in queue.
        let cachedMovies = try await discovery.chart(.movies)
        let cachedMovie = try #require(cachedMovies.entries.first)
        #expect(await transport.counts().tmdb == 1)
        let queuedTV = Task { try await discovery.chart(.tvSeries) }
        defer { queuedTV.cancel() }
        try #require(await waitBounded { pausingClock.isSleeping })
        // Revoke consent before the queued request wakes and leaves the queue.
        rig.prefs.setOnlinePosterMatching(false)
        pausingClock.releaseSleep()
        await #expect(throws: VodChartConsentError.consentRequired) {
            _ = try await queuedTV.value
        }
        #expect(await transport.counts().tmdb == 1, "revoked TMDB request must not leave the queue")

        // 4. With charts in the cache and NO view mounted, withdrawal blocks both chart(.movies) and searchTitle.
        await #expect(throws: VodChartConsentError.consentRequired) {
            _ = try await discovery.chart(.movies)
        }
        #expect(throws: VodChartConsentError.consentRequired) {
            _ = try discovery.searchTitle(for: cachedMovie, from: .movies)
        }
        #expect(await transport.counts().tmdb == 1)

        // Fresh unviewed session: populate cache, withdraw consent, verify searchTitle first (while cache holds the row),
        // then test pauseNextTMDB where the in-flight answer arrives after withdrawal and must not be cached.
        let directRig = try makeSession()
        defer {
            Task { await directRig.transport.releaseTMDB() }
            directRig.session.vod.itemStore.close()
            directRig.session.controller.library.close()
            try? FileManager.default.removeItem(at: directRig.folder)
        }
        directRig.prefs.keepOnlinePosterMatching()
        let directDiscovery = directRig.session.vod.discovery
        let directMovie = try #require(try await directDiscovery.chart(.movies).entries.first)
        #expect(await directRig.transport.counts().tmdb == 1)
        directRig.prefs.setOnlinePosterMatching(false)
        #expect(throws: VodChartConsentError.consentRequired) {
            _ = try directDiscovery.searchTitle(for: directMovie, from: .movies)
        }
        await #expect(throws: VodChartConsentError.consentRequired) {
            _ = try await directDiscovery.chart(.movies)
        }
        #expect(await directRig.transport.counts().tmdb == 1)

        // Re-grant consent, pause an in-flight TMDB chart request, withdraw consent before it returns,
        // and verify it throws consentRequired and caches nothing.
        directRig.prefs.setOnlinePosterMatching(true)
        await directRig.transport.pauseNextTMDB()
        let lateVariety = Task { try await directDiscovery.chart(.variety) }
        defer { lateVariety.cancel() }
        try #require(await waitBounded { await directRig.transport.isTMDBPaused() })
        #expect(await directRig.transport.counts().tmdb == 2)
        directRig.prefs.setOnlinePosterMatching(false)
        await directRig.transport.releaseTMDB()
        await #expect(throws: VodChartConsentError.consentRequired) {
            _ = try await lateVariety.value
        }
        directRig.prefs.setOnlinePosterMatching(true)
        let freshVariety = try await directDiscovery.chart(.variety)
        #expect(!freshVariety.entries.isEmpty)
        #expect(await directRig.transport.counts().tmdb == 3, "late TMDB answer arriving after withdrawal must not be cached")
    }

    @Test func posterCacheEnforcesConsentOnStartCompletionAndRemoveWhere() async throws {
        let tmdbURL = try #require(URL(string: "https://image.tmdb.org/t/p/w500/sample.jpg"))
        let jpeg = ArtworkTestSupport.jpeg(seed: 5)

        // 1. Direct consent guard on start, remove(where:) cancellation, and non-caching on completion when consent flips false.
        struct FetchGateState {
            var started = false
            var cancelled = false
            var continuation: CheckedContinuation<Void, Never>?
        }
        let fetchGate = OSAllocatedUnfairLock(initialState: FetchGateState())
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)

        let cache = VodPosterCache { _ in
            fetchCount.withLock { $0 += 1 }
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    let resumeNow = fetchGate.withLock { s -> Bool in
                        s.started = true
                        if s.cancelled || Task.isCancelled { return true }
                        s.continuation = cont
                        return false
                    }
                    if resumeNow { cont.resume() }
                }
            } onCancel: {
                let cont = fetchGate.withLock { s -> CheckedContinuation<Void, Never>? in
                    s.cancelled = true
                    let c = s.continuation
                    s.continuation = nil
                    return c
                }
                cont?.resume()
            }
            return Task.isCancelled ? nil : jpeg
        }
        defer {
            let cont = fetchGate.withLock { s -> CheckedContinuation<Void, Never>? in
                s.cancelled = true
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume()
        }

        // Not permitted -> 0 requests.
        let denied = await cache.image(for: tmdbURL, permitted: { false })
        #expect(denied == nil && fetchCount.withLock { $0 } == 0)

        // Permitted -> starts fetch; remove(where:) cancels the matching in-flight fetch immediately and never caches.
        let task = Task { await cache.image(for: tmdbURL, permitted: { true }) }
        defer { task.cancel() }
        try #require(await waitBounded { fetchGate.withLock { $0.started } })
        #expect(fetchCount.withLock { $0 } == 1)
        cache.remove { $0.host?.lowercased() == ArtworkService.tmdb.imageHost }
        try #require(fetchGate.withLock { $0.cancelled })
        let removedResult = await task.value
        #expect(removedResult == nil)
        #expect(fetchGate.withLock { $0.cancelled } == true)

        // 2. Tile on screen: consent changes to false while TMDB poster fetch is in flight -> result is neither returned nor cached.
        let tileFetchCount = OSAllocatedUnfairLock(initialState: 0)
        let tileGate = Rules073Gate()
        defer { tileGate.release() }
        let tileCache = VodPosterCache { request in
            tileFetchCount.withLock { $0 += 1 }
            if let url = request.url, tileFetchCount.withLock({ $0 }) == 1 {
                await tileGate.enter(url: url)
            }
            return jpeg
        }

        let card = VodChartCard(id: 301, kind: .movies, title: "晴空物语", caption: "2024", // l10n-ignore
                                rankChip: nil, posterURL: tmdbURL, spokenValue: "2024")
        let allowedBox = FlayerLocal(true)
        struct TileHarness: View {
            @ObservedObject var allowed: FlayerLocal<Bool>
            let card: VodChartCard
            var body: some View {
                VodChartTile(card: card, picture: nil, loadsPicture: true,
                             allowsPicture: { allowed.value }, reserveTitleLines: false, open: {})
                    .frame(width: 160, height: 260)
            }
        }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: TileHarness(allowed: allowedBox, card: card)
            .environment(\.vodPosterCache, tileCache)
            .flayerHostedRoot())
        host.frame = CGRect(x: 0, y: 0, width: 160, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        let didStart = await pump(host: host) { !tileGate.arrivedURLs().isEmpty }
        #expect(didStart && tileFetchCount.withLock { $0 } == 1)
        // Join the in-flight entry while still permitted so awaiting it deterministically observes completion.
        let observer = Task { await tileCache.image(for: tmdbURL, permitted: { allowedBox.value }) }
        for _ in 0..<20 { await Task.yield() }
        // Withdraw consent while the tile is still on screen, then let the download finish.
        allowedBox.value = false
        await pumpSteps(host: host, steps: 10)
        tileGate.release()
        #expect(await observer.value == nil)
        // Asking while consent is false sends 0 requests and returns nil.
        #expect(await tileCache.image(for: tmdbURL, permitted: { false }) == nil)
        #expect(tileFetchCount.withLock { $0 } == 1)
        // Asking again after consent returns triggers a fresh fetch, proving the unpermitted download was never cached.
        #expect(await tileCache.image(for: tmdbURL, permitted: { true }) != nil)
        #expect(tileFetchCount.withLock { $0 } == 2)
        withExtendedLifetime(window) {}
    }

    @Test func renderFixtureAndSettingsTextMatchD3Specification() throws {
        // 1. Render fixture registered, builds without creating VodStore, shows caption and Bangumi shelves only.
        let surface = try #require(FlayerRenderSurfaces.all.first { $0.name == "vod-charts-tmdb-consent" })
        let fixture = try #require(FlayerRenderSurfaces.vodPageFixture(named: "vod-charts-tmdb-consent"))
        let charts = try #require(fixture.charts)
        #expect(charts.data.tmdbConsent == .awaitsHomeNotice)
        #expect(charts.data.movies == nil && charts.data.tvSeries == nil && charts.data.variety == nil)
        #expect(charts.data.calendar?.isEmpty == false && charts.data.popular?.isEmpty == false)
        #expect(VodChartsRules.tmdbConsentCaption(for: charts.data)
                == FL("电影、剧集和综艺榜单来自 TMDB，在首页的“在线匹配海报”提示里点“知道了”后显示。"))

        let work = try ArtworkTestSupport.scratchFolder("rules073-d3-render")
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        let inMemory = FlayerInMemoryDefaults()
        try FlayerUITestEnvironment.$renderRoot.withValue(root) {
            try FlayerUITestEnvironment.$renderDefaults.withValue(inMemory) {
                let prefs = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
                try FlayerPreferencesStore.$scopedStore.withValue(prefs) {
                    let renderFixture = try FlayerRenderFixture(work: work)
                    defer { renderFixture.library.close() }
                    let env = FlayerRenderEnv(fixture: renderFixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                    let built = try surface.build(env)
                    built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                    built.view.layoutSubtreeIfNeeded()
                    let homeSession = try renderFixture.homeFixture().session
                    #expect(!homeSession.hasVodLoaded)
                }
            }
        }

        // 2. Settings switch text for `.homeRankings` explains the TMDB online-matching requirement.
        let homeRankingsRow = try #require(VodFeatureSettingsRules.rows.first { $0.id == .vod(.homeRankings) })
        let help = try #require(homeRankingsRow.help)
        #expect(help.contains("TMDB") && help.contains("Bangumi") && help.contains("在线匹配海报")) // l10n-ignore
    }

    private static func solidGreenJPEG() throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedRed: 0.0, green: 0.85, blue: 0.1, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: 32, height: 48).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .jpeg, properties: [:]))
    }

    private final class KeyableOffscreenWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private final class Rules073Gate: Sendable {
        private struct State {
            var released = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            var arrived: [URL] = []
        }
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        func enter(url: URL) async {
            await withCheckedContinuation { cont in
                let resumeNow = state.withLock { s -> Bool in
                    s.arrived.append(url)
                    if s.released { return true }
                    s.waiters.append(cont)
                    return false
                }
                if resumeNow { cont.resume() }
            }
        }

        func arrivedURLs() -> [URL] { state.withLock { $0.arrived } }

        func release() {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.released = true
                let w = s.waiters
                s.waiters.removeAll()
                return w
            }
            for w in waiters { w.resume() }
        }
    }

    @Test func r2PosterCacheRemovePredicatePreservesOtherDownloadsAndWaitersAndTileLeave() async throws {
        let jpeg = ArtworkTestSupport.jpeg(seed: 9)
        let bangumiURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/r2-bgm.jpg"))
        let sourceURL = try #require(URL(string: "https://a.example.invalid/r2-source.jpg"))
        let tmdbURL = try #require(URL(string: "https://image.tmdb.org/t/p/w500/r2-tmdb.jpg"))

        // 1. Bangumi + source + TMDB in flight; remove(where: isTMDB); all downloads finish:
        //    Bangumi and source are returned & cached; TMDB is neither returned nor cached.
        let counts1 = OSAllocatedUnfairLock<[URL: Int]>(initialState: [:])
        let gate1 = Rules073Gate()
        defer { gate1.release() }
        let cache1 = VodPosterCache { request in
            guard let url = request.url else { return nil }
            let n = counts1.withLock { d -> Int in d[url, default: 0] += 1; return d[url]! }
            if n == 1 {
                await gate1.enter(url: url)
            }
            // Deliberately ignore Task.isCancelled to prove remove(where:) still drops TMDB results.
            return jpeg
        }

        let bgmTask = Task { await cache1.image(for: bangumiURL) }
        let srcTask = Task { await cache1.image(for: sourceURL) }
        let tmdbTask = Task { await cache1.image(for: tmdbURL) }
        defer { bgmTask.cancel(); srcTask.cancel(); tmdbTask.cancel() }
        try #require(await waitBounded { gate1.arrivedURLs().count == 3 })
        #expect(Set(gate1.arrivedURLs()) == [bangumiURL, sourceURL, tmdbURL])

        cache1.remove { $0.host?.lowercased() == ArtworkService.tmdb.imageHost }
        gate1.release()

        let (bgmImg, srcImg, tmdbImg) = await (bgmTask.value, srcTask.value, tmdbTask.value)
        #expect(bgmImg != nil, "Bangumi download must survive TMDB remove(where:)")
        #expect(srcImg != nil, "Source download must survive TMDB remove(where:)")
        #expect(tmdbImg == nil, "TMDB download must not return after remove(where:)")

        // Bangumi and source are cached (no second fetch); TMDB was not cached (triggers second fetch).
        #expect(await cache1.image(for: bangumiURL) != nil)
        #expect(await cache1.image(for: sourceURL) != nil)
        #expect(counts1.withLock { $0[bangumiURL] } == 1)
        #expect(counts1.withLock { $0[sourceURL] } == 1)
        #expect(await cache1.image(for: tmdbURL) != nil)
        #expect(counts1.withLock { $0[tmdbURL] } == 2)

        // 2. Two waiters for one address, first one cancelled -> second gets the picture (1 fetch).
        let sharedURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/r2-shared.jpg"))
        let count2 = OSAllocatedUnfairLock(initialState: 0)
        let gate2 = Rules073Gate()
        defer { gate2.release() }
        let cache2 = VodPosterCache { request in
            count2.withLock { $0 += 1 }
            await gate2.enter(url: request.url ?? sharedURL)
            return jpeg
        }
        let waiter1 = Task { await cache2.image(for: sharedURL) }
        defer { waiter1.cancel() }
        try #require(await waitBounded { gate2.arrivedURLs().count == 1 })
        let waiter2 = Task { await cache2.image(for: sharedURL) }
        defer { waiter2.cancel() }
        for _ in 0..<20 { await Task.yield() }
        waiter1.cancel()
        for _ in 0..<20 { await Task.yield() }
        gate2.release()
        let (r1, r2) = await (waiter1.value, waiter2.value)
        #expect(r1 == nil)
        #expect(r2 != nil)
        #expect(count2.withLock { $0 } == 1)

        // 3. A tile that leaves while downloading still caches the picture for the next tile.
        let leaveURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/r2-leave.jpg"))
        let count3 = OSAllocatedUnfairLock(initialState: 0)
        let finished3 = OSAllocatedUnfairLock(initialState: false)
        let gate3 = Rules073Gate()
        defer { gate3.release() }
        let cache3 = VodPosterCache { request in
            count3.withLock { $0 += 1 }
            await gate3.enter(url: request.url ?? leaveURL)
            finished3.withLock { $0 = true }
            return jpeg
        }
        let card = VodChartCard(id: 901, kind: .popular, title: "星环战记", caption: "2024", // l10n-ignore
                                rankChip: nil, posterURL: leaveURL, spokenValue: "2024")
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(
            VodChartTile(card: card, picture: nil, loadsPicture: true, allowsPicture: { true }, reserveTitleLines: false, open: {})
                .frame(width: 160, height: 260)
                .environment(\.vodPosterCache, cache3)
                .flayerHostedRoot()
        ))
        host.frame = CGRect(x: 0, y: 0, width: 160, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        let startedLeave = await pump(host: host) { !gate3.arrivedURLs().isEmpty }
        try #require(startedLeave && count3.withLock { $0 } == 1)

        // Tile leaves before download completes; join the running in-flight task before releasing gate3
        // so awaiting it guarantees decode and cache insertion finish before the subsequent cache check.
        host.rootView = AnyView(EmptyView())
        await pumpSteps(host: host, steps: 20)
        let runningFetch = Task { await cache3.image(for: leaveURL) }
        defer { runningFetch.cancel() }
        for _ in 0..<10 { await Task.yield() }
        #expect(count3.withLock { $0 } == 1)
        gate3.release()
        #expect(await runningFetch.value != nil)
        #expect(finished3.withLock { $0 })
        let nextTileImage = await cache3.image(for: leaveURL)
        #expect(nextTileImage != nil)
        #expect(count3.withLock { $0 } == 1, "picture downloaded while tile left must be cached for the next tile")
        withExtendedLifetime(window) {}
    }

    @Test func r2ChartsWeekdayClickDuringPopularPosterDownloadKeepsPopularPosters() async throws {
        let rig = try makeSession()
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        // TMDB consent is not granted -> only Bangumi charts load, and weekday clicks leave in-flight popular posters intact.
        rig.prefs.value.onlinePosterMatching = true
        rig.prefs.value.onlinePosterNoticeVersion = 0

        let greenJPEG = try Self.solidGreenJPEG()
        let popURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/pop-1.jpg"))
        let fetchCounts = OSAllocatedUnfairLock<[URL: Int]>(initialState: [:])
        let popGate = Rules073Gate()
        let popFinished = OSAllocatedUnfairLock(initialState: false)
        defer { popGate.release() }
        let posterCache = VodPosterCache { request in
            guard let url = request.url else { return nil }
            let n = fetchCounts.withLock { d -> Int in d[url, default: 0] += 1; return d[url]! }
            if url == popURL, n == 1 {
                await popGate.enter(url: url)
                popFinished.withLock { $0 = true }
            }
            return greenJPEG
        }

        @MainActor final class PosterFramesBox { var pictures: [String: CGRect] = [:] }
        let posterFrames = PosterFramesBox()
        let layoutFrames = Frames()
        _ = NSApplication.shared
        let root = AnyView(
            VodChartsLive(session: rig.session)
                .frame(width: 960, height: 680, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in layoutFrames.values[id] = rect }
                .environment(\.flayerReportPosterFrames, true)
                .onPreferenceChange(FlayerPosterPictureFrameKey.self) { posterFrames.pictures = $0 }
                .environment(\.vodPosterCache, posterCache)
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
        )
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 680)
        let window = KeyableOffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        window.makeKey()
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        let today = VodDiscoveryCenter.bangumiWeekday(on: Date())
        let otherDay = today == 7 ? 1 : today + 1
        let todayCalURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/cal-\(today).jpg"))
        let otherCalURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/cal-\(otherDay).jpg"))

        // 1. Wait until initial load fetches today's calendar poster and pauses on popular poster pop-1.jpg.
        let initialReady = await pump(host: host) {
            !popGate.arrivedURLs().isEmpty
                && fetchCounts.withLock { $0[todayCalURL, default: 0] == 1 }
                && posterFrames.pictures["星环战记"] != nil // l10n-ignore
                && layoutFrames.values["vod.chart.weekdays"] != nil
        }
        #expect(initialReady)

        // 2. Click another weekday through the mounted segmented control while pop-1.jpg is still downloading.
        let weekdaysRect = try #require(layoutFrames.values["vod.chart.weekdays"])
        let weekdayItems = VodChartsRules.weekdayItems(today: today)
        let segX = weekdaysRect.minX + (CGFloat(otherDay - 1) + 0.5) * (weekdaysRect.width / CGFloat(weekdayItems.count))
        let segY = weekdaysRect.midY
        let viewPoint = NSPoint(x: segX, y: host.isFlipped ? segY : host.bounds.height - segY)
        let winPoint = host.convert(viewPoint, to: nil)
        let now = ProcessInfo.processInfo.systemUptime
        window.makeKey()
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: winPoint, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: winPoint, modifierFlags: [],
            timestamp: now + 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        ))
        window.sendEvent(down)
        window.sendEvent(up)

        // Wait until the mounted view switches to otherDay and fetches its calendar poster.
        let switchedWeekday = await pump(host: host) {
            fetchCounts.withLock { $0[otherCalURL, default: 0] == 1 }
        }
        #expect(switchedWeekday)

        // 3. Release pop-1.jpg download; join the existing in-flight task to deterministically await decode + MainActor delivery.
        let popObserver = Task { await posterCache.image(for: popURL) }
        for _ in 0..<20 { await Task.yield() }
        popGate.release()
        #expect(await popObserver.value != nil)
        #expect(popFinished.withLock { $0 })
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
            await Task.yield()
        }
        let popFrame = try #require(posterFrames.pictures["星环战记"]) // l10n-ignore
        let rep = try #require(FlayerRenderUI.capture(host, scale: 1))
        let cx = Int(popFrame.midX.rounded())
        let cy = Int(popFrame.midY.rounded())
        let color = try #require(rep.colorAt(x: cx, y: cy)?.usingColorSpace(.deviceRGB))
        let renderedGreen = color.greenComponent > 0.6 && color.redComponent < 0.3 && color.blueComponent < 0.3
        #expect(renderedGreen, "popular tile must display its poster (frame=\(popFrame) bounds=\(host.bounds) color=\(color))")
        #expect(await posterCache.image(for: popURL) != nil)
        #expect(fetchCounts.withLock { $0[popURL] } == 1, "popular poster must stay cached without re-downloading")
    }

    // Moving the mounted content re-emits geometry only for the currently visible cards,
    // so an old probe left over from the first load cannot count as a retained card.
    private struct ShiftedCharts: View {
        let session: FlayerSession
        @ObservedObject var inset: FlayerLocal<CGFloat>

        var body: some View {
            HStack(spacing: 0) {
                Color.clear.frame(width: inset.value)
                // Keep the chart width fixed as it moves: a trailing, right-aligned refresh
                // button would otherwise remain at the same x position and never re-emit.
                VodChartsLive(session: session).frame(width: 936)
                Spacer(minLength: 0)
            }
        }
    }

    @Test(arguments: [["/calendar"], ["/v0/search/subjects"], ["/calendar", "/v0/search/subjects"]], [false, true])
    func animeOnlyChartsHandleSingleAndDoubleFailures(_ failingPaths: [String], _ refresh: Bool) async throws {
        let rig = try makeSession(animeOnly: true)
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        rig.prefs.keepOnlinePosterMatching()
        try #require(rig.prefs.value.allowsOnlinePosterMatching)
        if !refresh { await rig.transport.setFailingPaths(Set(failingPaths)) }

        _ = NSApplication.shared
        let frames = Frames(), inset = FlayerLocal<CGFloat>(0)
        let posters = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 3))
        let host = NSHostingView(rootView:
            ShiftedCharts(session: rig.session, inset: inset)
                .frame(width: 960, height: 1400, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .environment(\.vodPosterCache, posters.cache)
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
        )
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 1400)
        let window = KeyableOffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        if refresh {
            window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            window.orderBack(nil)
            window.makeKey()
        }
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        func hasOldDaily() -> Bool { (101...107).contains { frames.values["vod.chart.card.calendar.\($0)"] != nil } }
        let oldHot = "vod.chart.card.popular.201", newDaily = "vod.chart.card.calendar.701", newHot = "vod.chart.card.popular.801"
        let dailyFailed = failingPaths.contains("/calendar"), hotFailed = failingPaths.contains("/v0/search/subjects")
        let bothFailed = dailyFailed && hotFailed
        if refresh {
            let initial = await pump(host: host) {
                hasOldDaily() && frames.values[oldHot] != nil && frames.values["vod.chart.refresh"] != nil
            }
            try #require(initial)
            // Distinct IDs distinguish a newly published chart from its cached contents.
            let days: [[String: Any]] = (1...7).map { day in
                ["weekday": ["id": day], "items": [["id": 701, "name": "晴空物语", "type": 2]]] // l10n-ignore
            }
            let hot: [String: Any] = ["data": [["id": 801, "name": "雾港的回声", "type": 2]]] // l10n-ignore
            let bodies = try ["/calendar": JSONSerialization.data(withJSONObject: days),
                              "/v0/search/subjects": JSONSerialization.data(withJSONObject: hot)]
            await rig.transport.setBangumiBodies(bodies)
            await rig.transport.setFailingPaths(Set(failingPaths))
            let refreshRect = try #require(frames.values["vod.chart.refresh"])
            let p = NSPoint(x: refreshRect.midX, y: host.isFlipped ? refreshRect.midY : host.bounds.height - refreshRect.midY)
            try #require(refreshRect.width > 0 && refreshRect.height > 0 && host.hitTest(p) != nil)
            let location = host.convert(p, to: nil), now = ProcessInfo.processInfo.systemUptime
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let down = type == .leftMouseDown
                let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: down ? now : now + 0.02, windowNumber: window.windowNumber, context: nil,
                    eventNumber: down ? 1 : 2, clickCount: 1, pressure: down ? 1 : 0))
                window.sendEvent(event)
            }
        }
        func published() -> Bool {
            if bothFailed { return frames.values[refresh ? "vod.chart.notice" : "emptyState.tile"] != nil }
            if dailyFailed { return frames.values[refresh ? newHot : oldHot] != nil }
            return refresh ? frames.values[newDaily] != nil : hasOldDaily()
        }
        let ready = await pump(host: host) { published() }
        try #require(ready)
        frames.values.removeAll()
        inset.value = 12
        let current = await pump(host: host) {
            published() && (!refresh || !dailyFailed || hasOldDaily())
                && (!refresh || !hotFailed || frames.values[oldHot] != nil)
                && ((!refresh && bothFailed) || frames.values["vod.chart.refresh"] != nil)
                && (!refresh || frames.values["vod.chart.notice"] != nil)
        }
        #expect(current, "Current layout probes: \(frames.values.keys.sorted())")
        if refresh || !bothFailed {
            let rect = frames.values["vod.chart.refresh"]
            #expect((rect?.width ?? 0) > 0 && (rect?.height ?? 0) > 0, "Refresh control must be reachable")
        }
        #expect(hasOldDaily() == (refresh ? dailyFailed : !dailyFailed))
        #expect((frames.values[oldHot] != nil) == (refresh ? hotFailed : !hotFailed))
        #expect((frames.values[newDaily] != nil) == (refresh && !dailyFailed))
        #expect((frames.values[newHot] != nil) == (refresh && !hotFailed))
        #expect((frames.values["emptyState.tile"] != nil) == (!refresh && bothFailed))
        #expect((frames.values["vod.chart.notice"] != nil) == refresh)
        #expect(frames.values["vod.chart.empty.picture"] == nil)
        let counts = await rig.transport.counts()
        #expect(counts.tmdb == 0 && counts.bangumi >= (refresh ? 4 : 2))
        #expect(posters.counts().tmdb == 0)
    }

    private func mountShiftedChartsForReload(session: FlayerSession, posterCache: VodPosterCache)
        -> (window: NSWindow, host: NSHostingView<AnyView>, frames: Frames, inset: FlayerLocal<CGFloat>) {
        _ = NSApplication.shared
        let frames = Frames(), inset = FlayerLocal<CGFloat>(0)
        let host = NSHostingView(rootView: AnyView(
            ShiftedCharts(session: session, inset: inset)
                .frame(width: 960, height: 1400, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .environment(\.vodPosterCache, posterCache)
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
        ))
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 1400)
        let window = KeyableOffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        window.makeKey()
        return (window, host, frames, inset)
    }

    @Test(arguments: [false, true])
    func animeOnlyWeekdayChangeDependsOnCalendarNotMissingPopular(_ calendarFails: Bool) async throws {
        let rig = try makeSession(animeOnly: true)
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        rig.prefs.keepOnlinePosterMatching()
        await rig.transport.setFailingPaths(["/v0/search/subjects"])
        let posters = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 3))
        let mounted = mountShiftedChartsForReload(session: rig.session, posterCache: posters.cache)
        defer {
            mounted.window.orderOut(nil)
            mounted.window.contentView = nil
            mounted.window.close()
        }
        let host = mounted.host, frames = mounted.frames, window = mounted.window
        let today = VodDiscoveryCenter.bangumiWeekday(on: Date())
        let next = today == 7 ? 1 : today + 1
        let oldCard = "vod.chart.card.calendar.\(100 + today)"
        let nextCard = "vod.chart.card.calendar.\(100 + next)"
        let initial = await pump(host: host) {
            frames.values[oldCard] != nil && frames.values["vod.chart.weekdays"] != nil
        }
        try #require(initial)
        #expect(frames.values["vod.chart.card.popular.201"] == nil)
        #expect(frames.values["vod.chart.notice"] == nil)

        // Invalidate provider cache via the shipped configuration-change path so both
        // calendar success and calendar failure pass through the real transport.
        await rig.transport.resetCounts()
        await rig.transport.setFailingPaths(calendarFails ? ["/calendar", "/v0/search/subjects"] : ["/v0/search/subjects"])
        rig.session.vod.discovery.configurationChanged()
        let rect = try #require(frames.values["vod.chart.weekdays"])
        let slots = VodChartsRules.weekdayItems(today: today)
        let x = rect.minX + (CGFloat(next - 1) + 0.5) * (rect.width / CGFloat(slots.count))
        let p = NSPoint(x: x, y: host.isFlipped ? rect.midY : host.bounds.height - rect.midY)
        try #require(host.hitTest(p) != nil)
        let location = host.convert(p, to: nil), now = ProcessInfo.processInfo.systemUptime
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let down = type == .leftMouseDown
            let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: down ? now : now + 0.02, windowNumber: window.windowNumber, context: nil,
                eventNumber: down ? 1 : 2, clickCount: 1, pressure: down ? 1 : 0))
            window.sendEvent(event)
        }
        let readyProbe = calendarFails ? "vod.chart.notice" : nextCard
        let ready = await pump(host: host) { frames.values[readyProbe] != nil }
        try #require(ready)

        // Recollect the visible layout rather than trusting geometry from before the click.
        frames.values.removeAll()
        mounted.inset.value = 12
        let current = await pump(host: host) {
            frames.values[readyProbe] != nil && frames.values[calendarFails ? oldCard : nextCard] != nil
                && frames.values["vod.chart.refresh"] != nil
        }
        #expect(current, "Current layout probes: \(frames.values.keys.sorted())")
        #expect((frames.values[oldCard] != nil) == calendarFails)
        #expect((frames.values[nextCard] != nil) == !calendarFails)
        #expect((frames.values["vod.chart.notice"] != nil) == calendarFails)
        #expect(frames.values["vod.chart.shelf.popular"] == nil)
        #expect(frames.values["vod.chart.empty.picture"] == nil)
        let counts = await rig.transport.counts()
        #expect(counts.bangumi >= 2 && counts.tmdb == 0)
        #expect(posters.counts().tmdb == 0)
    }

    @Test func switchingToAnimeOnlyRetainsLastGoodPopularWhenReloadFails() async throws {
        let rig = try makeSession()
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        rig.prefs.keepOnlinePosterMatching()
        try #require(rig.prefs.value.allowsOnlinePosterMatching)
        let posters = Self.makePosterCounter(jpeg: ArtworkTestSupport.jpeg(seed: 3))
        let mounted = mountShiftedChartsForReload(session: rig.session, posterCache: posters.cache)
        defer {
            mounted.window.orderOut(nil)
            mounted.window.contentView = nil
            mounted.window.close()
        }
        let host = mounted.host, frames = mounted.frames
        let today = VodDiscoveryCenter.bangumiWeekday(on: Date())
        let oldCalendar = "vod.chart.card.calendar.\(100 + today)"
        let popular = "vod.chart.card.popular.201", freshCalendar = "vod.chart.card.calendar.701"
        let initial = await pump(host: host) {
            frames.values[oldCalendar] != nil && frames.values[popular] != nil
                && frames.values["vod.chart.card.movies.301"] != nil
                && frames.values["vod.chart.card.tvSeries.401"] != nil
                && frames.values["vod.chart.card.variety.501"] != nil
                && posters.counts().tmdb >= 3
        }
        try #require(initial)
        let days: [[String: Any]] = (1...7).map { day in
            ["weekday": ["id": day], "items": [["id": 701, "name": "晴空物语", "type": 2]]] // l10n-ignore
        }
        await rig.transport.setBangumiBodies(["/calendar": try JSONSerialization.data(withJSONObject: days)])
        await rig.transport.setFailingPaths(["/v0/search/subjects"])
        await rig.transport.resetCounts()
        posters.reset()
        rig.session.vod.discovery.configurationChanged()
        rig.prefs.value.vodSupply.options.animeOnlyCharts = true
        let ready = await pump(host: host) { frames.values[freshCalendar] != nil }
        try #require(ready)

        frames.values.removeAll()
        mounted.inset.value = 12
        let current = await pump(host: host) {
            frames.values[freshCalendar] != nil && frames.values[popular] != nil
                && frames.values["vod.chart.refresh"] != nil && frames.values["vod.chart.notice"] != nil
        }
        #expect(current, "Current layout probes: \(frames.values.keys.sorted())")
        #expect(frames.values[oldCalendar] == nil)
        #expect(frames.values[freshCalendar] != nil && frames.values[popular] != nil)
        #expect(frames.values["vod.chart.shelf.movies"] == nil)
        #expect(frames.values["vod.chart.shelf.tvSeries"] == nil)
        #expect(frames.values["vod.chart.shelf.variety"] == nil)
        #expect(frames.values["vod.chart.notice"] != nil && frames.values["vod.chart.empty.picture"] == nil)
        let counts = await rig.transport.counts()
        #expect(counts.bangumi >= 2 && counts.tmdb == 0)
        #expect(posters.counts().tmdb == 0)

        // Exercise the notice's actual Retry action: the previously missing response
        // now succeeds, updates its old card and clears the stale notice.
        let newHot = "vod.chart.card.popular.801"
        let hot: [String: Any] = ["data": [["id": 801, "name": "雾港的回声", "type": 2]]] // l10n-ignore
        await rig.transport.setBangumiBodies(["/calendar": try JSONSerialization.data(withJSONObject: days),
                                             "/v0/search/subjects": try JSONSerialization.data(withJSONObject: hot)])
        await rig.transport.setFailingPaths([])
        await rig.transport.resetCounts()
        try clickChartRetry(host: host, window: mounted.window, frames: frames)
        let reloaded = await pump(host: host) { frames.values[newHot] != nil }
        try #require(reloaded)
        frames.values.removeAll()
        mounted.inset.value = 0
        let visible = await pump(host: host) {
            frames.values[newHot] != nil && frames.values[freshCalendar] != nil && frames.values["vod.chart.refresh"] != nil
        }
        #expect(visible)
        #expect(frames.values[popular] == nil && frames.values["vod.chart.notice"] == nil)
        let afterRetry = await rig.transport.counts()
        #expect(afterRetry.bangumi >= 2 && afterRetry.tmdb == 0)
    }

    private func clickChartRetry(host: NSView, window: NSWindow, frames: Frames) throws {
        let rect = try #require(frames.values["vod.chart.notice"])
        // At the fixed wide test width, FlayerInlineNotice's action row is right-aligned;
        // choose a point inside the Retry chip rather than the text to its left.
        let x = rect.maxX - FlayerMetrics.noticePaddingHorizontal - FlayerMetrics.chipPadding - 2
        let p = NSPoint(x: x, y: host.isFlipped ? rect.midY : host.bounds.height - rect.midY)
        try #require(rect.width > 0 && rect.height > 0 && host.hitTest(p) != nil)
        let location = host.convert(p, to: nil), now = ProcessInfo.processInfo.systemUptime
        window.makeKey()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let down = type == .leftMouseDown
            let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: down ? now : now + 0.02, windowNumber: window.windowNumber, context: nil,
                eventNumber: down ? 1 : 2, clickCount: 1, pressure: down ? 1 : 0))
            window.sendEvent(event)
        }
    }

    // Verify the actual notice action for each request reason through the shipped presentation.
    // Supplying a picture closure keeps this fixture entirely offline.
    private func verifyStaleNoticeRetry(_ data: VodChartsData, now: Date) async throws {
        _ = NSApplication.shared
        let frames = Frames()
        var retried = false
        var actions = VodChartsActions()
        actions.retry = { retried = true }
        let host = NSHostingView(rootView: AnyView(
            VodChartsBody(data: data, now: now, posters: { _ in nil }, actions: actions)
                .frame(width: 936, height: 780, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in frames.values[id] = rect }
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
        ))
        host.frame = CGRect(x: 0, y: 0, width: 936, height: 780)
        let window = KeyableOffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        window.makeKey()
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        let shown = await pump(host: host) { frames.values["vod.chart.notice"] != nil }
        try #require(shown)
        try clickChartRetry(host: host, window: window, frames: frames)
        let activated = await pump(host: host) { retried }
        #expect(activated, "The stale-cache notice must offer a working Retry action")
    }

    @Test func animeReloadKeepsSameWeekdayCalendarButNeverReusesAFormerWeekday() async throws {
        let day = 2, otherDay = 3
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = VodChartEntry(id: 101, title: "时轨之门", originalTitle: "时轨之门", year: 2024, weekday: day) // l10n-ignore
        let hot = VodChartEntry(id: 201, title: "星环战记", originalTitle: "星环战记", year: 2024, weekday: nil) // l10n-ignore
        let dailyPage = VodChartPage(entries: [old], fetchedAt: now.addingTimeInterval(-100))
        let hotPage = VodChartPage(entries: [hot], fetchedAt: now.addingTimeInterval(-300))
        let freshCalendar = VodChartPage(entries: [old], fetchedAt: now)
        let freshPopular = VodChartPage(entries: [hot], fetchedAt: now)
        for reason in [VodChartsRequest.Reason.initial, .refresh, .expired] {
            // The .initial case actually switches from all-media to anime-only.
            let first = VodChartsRequest(weekday: day, animeOnly: reason != .initial)
            var state = VodChartsState(today: day, animeOnly: first.animeOnly)
            state.begin(first)
            state.publish(calendar: dailyPage, popular: hotPage, for: first, current: first)
            let oldCard = try #require(state.data.calendar?.first)
            let reload = first.next(reason, animeOnly: true)
            state.begin(reload)

            var keepsHot = state, keepsBoth = state
            keepsHot.publishAll(calendar: freshCalendar, popular: nil, movies: nil, tvSeries: nil, variety: nil,
                                for: reload, current: reload)
            #expect(keepsHot.data.failure == .staleCache(fetchedAt: hotPage.fetchedAt))
            #expect(keepsHot.data.popular == [VodChartsRules.card(from: hot, kind: .popular)])
            keepsBoth.publishAll(calendar: nil, popular: nil, movies: nil, tvSeries: nil, variety: nil,
                                 for: reload, current: reload)
            #expect(keepsBoth.data.failure == .staleCache(fetchedAt: hotPage.fetchedAt))

            state.publishAll(calendar: nil, popular: freshPopular, movies: nil, tvSeries: nil, variety: nil,
                             for: reload, current: reload)
            #expect(state.data.calendar == [oldCard])
            #expect(state.entry(for: oldCard) == old)
            #expect(state.data.failure == .staleCache(fetchedAt: dailyPage.fetchedAt))
            try await verifyStaleNoticeRetry(state.data, now: now)
            let differentDay = reload.next(reason, day: otherDay)
            state.begin(differentDay)
            state.publishAll(calendar: nil, popular: freshPopular, movies: nil, tvSeries: nil, variety: nil,
                             for: differentDay, current: differentDay)
            #expect(state.data.calendar == nil && state.data.weekday == otherDay)
            #expect(state.entry(for: oldCard) == nil)
            #expect(state.data.failure == (reason == .expired ? .entryExpired : nil))
        }
    }

    @Test func r3BangumiChartsStayIndependentWithoutTMDBConsent() async throws {
        let jpeg = ArtworkTestSupport.jpeg(seed: 3)

        // 1. Consent missing, popular fails, calendar succeeds -> calendar shelf + consent caption, no error notice.
        do {
            let rig = try makeSession()
            defer {
                rig.session.vod.itemStore.close()
                rig.session.controller.library.close()
                try? FileManager.default.removeItem(at: rig.folder)
            }
            rig.prefs.value.onlinePosterMatching = true
            rig.prefs.value.onlinePosterNoticeVersion = 0
            await rig.transport.setFailingPaths(["/v0/search/subjects"])
            let posterRig = Self.makePosterCounter(jpeg: jpeg)
            let mounted = mountLiveCharts(session: rig.session, posterCache: posterRig.cache)
            defer { withExtendedLifetime(mounted.window) {} }

            let loaded = await pump(host: mounted.host) {
                mounted.frames.values["vod.chart.shelf.calendar"] != nil
                    && mounted.frames.values["vod.chart.tmdbConsent"] != nil
            }
            #expect(loaded, "calendar shelf and consent caption must appear when popular fails without TMDB consent")
            #expect(mounted.frames.values["vod.chart.shelf.popular"] == nil)
            #expect(mounted.frames.values["vod.chart.notice"] == nil)
            #expect(await rig.transport.counts().tmdb == 0)
        }

        // 2. Consent missing, calendar fails, popular succeeds -> popular shelf + consent caption, no error notice.
        do {
            let rig = try makeSession()
            defer {
                rig.session.vod.itemStore.close()
                rig.session.controller.library.close()
                try? FileManager.default.removeItem(at: rig.folder)
            }
            rig.prefs.value.onlinePosterMatching = true
            rig.prefs.value.onlinePosterNoticeVersion = 0
            await rig.transport.setFailingPaths(["/calendar"])
            let posterRig = Self.makePosterCounter(jpeg: jpeg)
            let mounted = mountLiveCharts(session: rig.session, posterCache: posterRig.cache)
            defer { withExtendedLifetime(mounted.window) {} }

            let loaded = await pump(host: mounted.host) {
                mounted.frames.values["vod.chart.shelf.popular"] != nil
                    && mounted.frames.values["vod.chart.tmdbConsent"] != nil
            }
            #expect(loaded, "popular shelf and consent caption must appear when calendar fails without TMDB consent")
            #expect(mounted.frames.values["vod.chart.shelf.calendar"] == nil)
            #expect(mounted.frames.values["vod.chart.notice"] == nil)
            #expect(await rig.transport.counts().tmdb == 0)
        }

        // 3. Consent missing, both Bangumi charts fail -> error state with retry (no shelves, no consent caption).
        do {
            let rig = try makeSession()
            defer {
                rig.session.vod.itemStore.close()
                rig.session.controller.library.close()
                try? FileManager.default.removeItem(at: rig.folder)
            }
            rig.prefs.value.onlinePosterMatching = true
            rig.prefs.value.onlinePosterNoticeVersion = 0
            await rig.transport.setFailingPaths(["/calendar", "/v0/search/subjects"])
            let posterRig = Self.makePosterCounter(jpeg: jpeg)
            let mounted = mountLiveCharts(session: rig.session, posterCache: posterRig.cache)
            defer { withExtendedLifetime(mounted.window) {} }

            let failedShown = await pump(host: mounted.host) {
                mounted.frames.values["emptyState.tile"] != nil
            }
            #expect(failedShown, "both Bangumi charts failing must show the unavailable error state with retry")
            #expect(mounted.frames.values["vod.chart.shelf.calendar"] == nil)
            #expect(mounted.frames.values["vod.chart.shelf.popular"] == nil)
            #expect(mounted.frames.values["vod.chart.tmdbConsent"] == nil)
            #expect(await rig.transport.counts().tmdb == 0)
        }
    }

    @Test func r3WeekdayClickWhileTMDBLoadsAfterConsentStillLoadsTMDBCharts() async throws {
        let rig = try makeSession()
        defer {
            Task { await rig.transport.releaseTMDB() }
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        rig.prefs.value.onlinePosterMatching = true
        rig.prefs.value.onlinePosterNoticeVersion = 0

        let jpeg = ArtworkTestSupport.jpeg(seed: 4)
        let fetchCounts = OSAllocatedUnfairLock<[URL: Int]>(initialState: [:])
        let posterCache = VodPosterCache { request in
            if let url = request.url { fetchCounts.withLock { $0[url, default: 0] += 1 } }
            return jpeg
        }
        let layoutFrames = Frames()
        _ = NSApplication.shared
        let root = AnyView(
            VodChartsLive(session: rig.session)
                .frame(width: 960, height: 850, alignment: .topLeading)
                .coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerLayoutProbe) { id, rect in layoutFrames.values[id] = rect }
                .environment(\.vodPosterCache, posterCache)
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: true))
                .flayerHostedRoot()
        )
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 850)
        let window = KeyableOffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        window.makeKey()
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        let today = VodDiscoveryCenter.bangumiWeekday(on: Date())
        let otherDay = today == 7 ? 1 : today + 1
        let otherCalURL = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/cal-\(otherDay).jpg"))

        // 1. Initial load without consent shows Bangumi shelves only.
        let initialBangumi = await pump(host: host) {
            layoutFrames.values["vod.chart.shelf.calendar"] != nil
                && layoutFrames.values["vod.chart.shelf.popular"] != nil
                && layoutFrames.values["vod.chart.weekdays"] != nil
        }
        try #require(initialBangumi)
        #expect(layoutFrames.values["vod.chart.shelf.movies"] == nil)

        // 2. Pause TMDB requests, then grant consent.
        await rig.transport.pauseNextTMDB()
        rig.prefs.keepOnlinePosterMatching()
        let tmdbPaused = await pump(host: host) { await rig.transport.isTMDBPaused() }
        try #require(tmdbPaused)

        // 3. While TMDB is loading, click another weekday on the mounted view.
        let weekdaysRect = try #require(layoutFrames.values["vod.chart.weekdays"])
        let weekdayItems = VodChartsRules.weekdayItems(today: today)
        let segX = weekdaysRect.minX + (CGFloat(otherDay - 1) + 0.5) * (weekdaysRect.width / CGFloat(weekdayItems.count))
        let segY = weekdaysRect.midY
        let viewPoint = NSPoint(x: segX, y: host.isFlipped ? segY : host.bounds.height - segY)
        let winPoint = host.convert(viewPoint, to: nil)
        let now = ProcessInfo.processInfo.systemUptime
        window.makeKey()
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: winPoint, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: winPoint, modifierFlags: [],
            timestamp: now + 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        ))
        window.sendEvent(down)
        window.sendEvent(up)
        await pumpSteps(host: host, steps: 15)

        // 4. Release TMDB: both the new weekday's calendar AND all three TMDB charts must appear!
        await rig.transport.releaseTMDB()
        let allLoaded = await pump(host: host) {
            fetchCounts.withLock { $0[otherCalURL, default: 0] >= 1 }
                && layoutFrames.values["vod.chart.shelf.movies"] != nil
                && layoutFrames.values["vod.chart.shelf.tvSeries"] != nil
                && layoutFrames.values["vod.chart.shelf.variety"] != nil
        }
        #expect(allLoaded, "clicking another weekday while TMDB loads after consent must still deliver the new weekday and all three TMDB charts")
    }

    @Test func r3ChartsLoadDoesNotRemovePostersAndAnimeOnlyWithConsentKeepsTMDBCache() async throws {
        let rig = try makeSession(animeOnly: true)
        defer {
            rig.session.vod.itemStore.close()
            rig.session.controller.library.close()
            try? FileManager.default.removeItem(at: rig.folder)
        }
        rig.prefs.keepOnlinePosterMatching()

        let jpeg = ArtworkTestSupport.jpeg(seed: 6)
        let sourceTMDBPoster = try #require(URL(string: "https://image.tmdb.org/t/p/w500/source-owned.jpg"))
        let fetchCounts = OSAllocatedUnfairLock<[URL: Int]>(initialState: [:])
        let posterCache = VodPosterCache { request in
            if let url = request.url { fetchCounts.withLock { $0[url, default: 0] += 1 } }
            return jpeg
        }

        // Pre-populate a source poster on the TMDB image host and a cached TMDB chart while consent is granted.
        #expect(await posterCache.image(for: sourceTMDBPoster) != nil)
        #expect(fetchCounts.withLock { $0[sourceTMDBPoster] } == 1)
        _ = try await rig.session.vod.discovery.chart(.movies)
        #expect(await rig.transport.counts().tmdb == 1)

        // Mount charts in anime-only mode with consent granted: load() must neither remove posters nor wipe TMDB chart cache.
        let mounted = mountLiveCharts(session: rig.session, posterCache: posterCache)
        defer { withExtendedLifetime(mounted.window) {} }
        let loaded = await pump(host: mounted.host) {
            mounted.frames.values["vod.chart.shelf.calendar"] != nil
                && mounted.frames.values["vod.chart.shelf.popular"] != nil
        }
        #expect(loaded)
        #expect(await posterCache.image(for: sourceTMDBPoster) != nil)
        #expect(fetchCounts.withLock { $0[sourceTMDBPoster] } == 1, "anime-only load with consent must not evict TMDB-host posters")
        _ = try await rig.session.vod.discovery.chart(.movies)
        #expect(await rig.transport.counts().tmdb == 1, "anime-only load with consent must not clear cached TMDB charts")

        // Withdrawing consent via onChange(of: tmdbConsent) DOES clear both TMDB charts and TMDB-host posters.
        rig.prefs.setOnlinePosterMatching(false)
        let cleared = await pump(host: mounted.host) {
            !posterCache.cachedURLs.contains(sourceTMDBPoster)
        }
        #expect(cleared, "consent withdrawal must still remove TMDB-host posters via onChange")
        await #expect(throws: VodChartConsentError.consentRequired) {
            _ = try await rig.session.vod.discovery.chart(.movies)
        }
    }

    @Test func r3PosterCachePrunesEvictedTrackedURLsBeyondTwiceCountLimit() async throws {
        let jpeg = ArtworkTestSupport.jpeg(seed: 7)
        let limit = 2
        let cache = VodPosterCache(countLimit: limit) { _ in jpeg }
        var lastURL: URL?
        for i in 1...10 {
            let url = try #require(URL(string: "https://lain.bgm.tv/pic/cover/c/prune-\(i).jpg"))
            let img = await cache.image(for: url)
            #expect(img != nil)
            #expect(cache.cachedURLs.count <= limit * 2,
                    "tracked cachedURLs must never exceed 2 * countLimit after insertion \(i), got \(cache.cachedURLs.count)")
            lastURL = url
        }
        #expect(cache.cachedURLs.count <= limit * 2 && cache.cachedURLs.count < 10)
        if let lastURL {
            #expect(cache.cachedURLs.contains(lastURL))
        }
    }
}
