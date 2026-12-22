import AppKit
import Combine
import Foundation
import SwiftUI
import os
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct PosterConsentSurfacesTests {
    @MainActor private struct Rig {
        let lib: HomeLibraryRig
        let home: FlayerHomeService
        let prefs: FlayerPreferencesStore
        let transport: FakeArtworkTransport
        init(probe: @escaping @Sendable (URL) async -> Double? = { _ in nil }) throws {
            let library = try HomeLibraryRig(label: "poster")
            lib = library
            let store = FlayerPreferencesStore(fileURL: library.root.appendingPathComponent("prefs.json"),
                                                mediaServerTokens: MemoryMediaServerTokenStore())
            prefs = store
            let trace = FakeArtworkTransport(.init())
            transport = trace
            let online = OnlineArtworkService.fake(transport: trace, clock: FakeArtworkClock(),
                                                   keys: .fake(saved: OnlineFixtures.key), isolated: false)
            home = FlayerHomeService(library: library.library, preferences: store, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }), drives: RemoteDriveRegistry(), isPassive: false,
                                     probeDuration: probe)
        }
        func title() async throws -> HomeTitle {
            try lib.insert("晴空物语 (2020).mkv", daysAgo: 1, position: 600) // l10n-ignore
            home.applyPreferences(); await home.settled()
            await home.model.refreshAndWait()
            return try #require(home.model.model.allTitles.first)
        }
        func finish() { home.model.reader.close(); lib.finish() }
    }

    private struct OpenPage: View {
        let model: TitleDetailModel
        let title: HomeTitle
        let home: FlayerHomeService

        var body: some View {
            Color.clear.frame(width: 24, height: 24)
                .modifier(TitleDetailScreen.LoadTask(model: model, title: title, posters: home.posters,
                                                     preferences: home.preferences.value))
        }
    }

    @Test func alreadyOpenPageRefreshesOnTheFirstAnswer() async throws {
        let r = try Rig(); defer { r.finish() }
        let title = try await r.title()
        let store = try #require(r.lib.library.artworkStore)
        try store.lockMatch(key: title.key, provider: "tmdb", providerID: "501",
                            contentFacts: PosterContentFacts(media: .movie, genreIDs: []), confirmedTileWide: true)
        let model = TitleDetailModel(title: title, home: r.home)
        var sawPending = false
        var sawFinished = false
        var startedLoads = 0
        let watch = model.$enrichment.sink { state in
            if state == .loading { startedLoads += 1 }
            if state == .none(.noticeUnanswered) { sawPending = true }
            if state == .unavailable { sawFinished = true }
        }
        defer { watch.cancel(); model.stop() }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: OpenPage(model: model, title: title, home: r.home))
        let holder = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 24, height: 24), styleMask: .borderless,
                              backing: .buffered, defer: false)
        holder.isReleasedWhenClosed = false
        holder.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { holder.contentView = nil; holder.close() }
        try #require(await wait(2) { sawPending })
        #expect(r.transport.count == 0)
        await r.home.turnOnOnlineMatching()
        try #require(await wait(2) { sawFinished })
        func requests() -> Int { r.transport.requests.filter { $0.url.path == "/3/movie/501" }.count }
        let afterFirstAnswer = requests()
        #expect(afterFirstAnswer > 0)
        #expect(startedLoads == 1)
        let oldKey = TitleDetailScreen.loadKey(for: title, posters: r.home.posters, preferences: r.prefs.value)
        await r.home.turnOnOnlineMatching()
        host.layoutSubtreeIfNeeded()
        #expect(TitleDetailScreen.loadKey(for: title, posters: r.home.posters, preferences: r.prefs.value) == oldKey)
        #expect(requests() == afterFirstAnswer && startedLoads == 1)
    }

    @Test func allFourStatesTellTheTruthInPageDialogAndSettings() async throws {
        for on in [false, true] {
            for answered in [false, true] {
                let r = try Rig(); defer { r.finish() }
                var p = r.prefs.value
                p.onlinePosterMatching = on
                p.onlinePosterNoticeVersion = answered ? FlayerPreferences.currentOnlinePosterNoticeVersion : 0
                r.prefs.value = p
                let title = try await r.title()
                let dialog = HomeMatchModel(title: title, backend: .live(home: r.home, title: title))
                var page: TitleDetailEnrichment<TMDBTitleDetails>?
                for await state in r.home.titleDetail.titleDetails(for: title) { page = state }
                await dialog.search()
                let actual = try #require(page)
                let expected: TitleDetailUnavailableReason = !on ? .matchingOff : (answered ? .noMatch : .noticeUnanswered)
                #expect(actual == .none(expected))
                let hintText = !on ? TitleDetailText.matchingOff : (answered ? TitleDetailText.noMatch : TitleDetailText.noticeUnanswered)
                #expect(actual.message == hintText)
                guard case .hint(let hint) = TitleDetailCard.overviewArea(actual) else { Issue.record("Missing page hint"); continue }
                #expect(hint.text == hintText)
                #expect(hint.offersKeepOn == (on && !answered))
                #expect(hint.offersMatch == (on && answered))
                #expect(r.home.showsOnlineNotice == (on && !answered))
                if on && answered {
                    #expect(dialog.phase == .empty)
                    #expect(dialog.phase.matchingNoticeTitle == nil)
                    #expect(VodFeatureSettingsRules.enrichmentWarning(p) == nil)
                    #expect(r.transport.count > 0)
                } else {
                    #expect(dialog.phase == (on ? .noticeUnanswered : .matchingOff))
                    #expect(dialog.phase.matchingNoticeTitle == hintText)
                    #expect(VodFeatureSettingsRules.enrichmentWarning(p) == (on ? FL("确认在线匹配海报提示后，才会发送片名。") : FL("需要同时开启“通用”设置里的“记录播放历史与媒体库”和“在线匹配海报”，这一项才会生效。")))
                    #expect(r.transport.count == 0)
                }
            }
        }
    }

    @Test func seasonZeroSchedulesOnlyAfterTheFirstAnswer() async throws {
        let r = try Rig(); defer { r.finish() }
        let title = try await r.title()
        let model = TitleDetailModel(title: title, home: r.home)
        defer { model.stop() }
        model.ensureSeason0Loaded()
        #expect(model.completedSeasonLoads.contains(0))
        #expect(!model.requestedSeasonNumbers.contains(0) && model.seasonLoadTasks[0] == nil)
        await r.home.turnOnOnlineMatching()
        model.ensureSeason0Loaded()
        #expect(model.requestedSeasonNumbers.contains(0))
        let work = try #require(model.seasonLoadTasks[0])
        await work.value
    }

    @Test func sessionCinemaArtworkGuardFollowsTheFirstAnswer() async throws {
        let r = try Rig(); defer { r.finish() }
        await FlayerPreferencesStore.$scopedStore.withValue(r.prefs) {
            r.prefs.value.vodEnabled = true
            r.prefs.value.cinemaEnabled = true
            r.prefs.value.cinema.onlineEnrichment = true
            let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
                                                 playlist: PlaylistStore(fileURL: r.lib.root.appendingPathComponent("queue.json"), preferences: nil, persistHistory: true),
                                                 library: r.lib.library, commandDefaults: nil, installsCommandRuntime: false)
            let session = FlayerSession(controller: controller)
            session.attachedPreferences = r.prefs
            session.home = r.home
            let cinema = session.cinema
            // Isolate the real session-supplied permission from the additional per-source owner policy.
            // The passive status accessor cannot perform a lookup.
            cinema.artwork.ownerAllowsLookup = { _, _ in true }
            #expect(cinema.artwork.onlineLookupState(for: "fixture") == .disabled)
            r.prefs.keepOnlinePosterMatching()
            #expect(cinema.artwork.onlineLookupState(for: "fixture") == .notTried)
            #expect(r.transport.count == 0)
            cinema.stop()
            await controller.shutdown()
        }
    }

    /// A real local library and sibling folders. Everything, including the injected metadata and probe,
    /// remains inside the scratch library.
    private func series(_ r: Rig, includeUnits: Bool) throws -> (HomeTitle, URL) {
        let base = r.lib.root.appendingPathComponent("星环战记 (2011)", isDirectory: true) // l10n-ignore
        let folder = base.appendingPathComponent("S01", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if includeUnits {
            let other = base.appendingPathComponent("雾港的回声", isDirectory: true) // l10n-ignore
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            for file in ["01.mkv", "02.mkv", "03.mkv"] { try Data([0]).write(to: other.appendingPathComponent(file)) }
        }
        let store = try #require(r.lib.library.artworkStore)
        let names = includeUnits ? ["S01E01.mkv", "S01E02.mkv"] : ["S01E01.mkv", "S01E02.mkv", "S01E03.mkv", "雾港的回声.mkv"] // l10n-ignore
        var items: [HomeItem] = []
        for (i, name) in names.enumerated() {
            let n: Int? = i == 3 ? nil : i + 1
            let seconds: Double = i == 3 ? 0 : (i == 2 ? 8100 : 1440)
            let (id, url) = try r.lib.insert(name, daysAgo: Double(i + 1), duration: seconds, folder: folder.path)
            try Data([0]).write(to: url)
            var parsed = ParsedMediaTitle()
            parsed.title = "星环战记"; parsed.year = 2011; parsed.season = 1; parsed.episode = n; parsed.kind = .episode // l10n-ignore
            try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: parsed))
            items.append(HomeItem(id: id, url: url, title: url.deletingPathExtension().lastPathComponent, season: 1, episode: n,
                                  duration: seconds, resumePosition: 0, watched: false, lastPlayed: HomeFixtures.epoch))
        }
        let key = "星环战记|2011" // l10n-ignore
        let title = HomeTitle(key: key, memberKeys: [key], displayTitle: "星环战记", kind: .series, guess: .anime, year: 2011, // l10n-ignore
                              items: items, resumeItem: items[0], lastPlayed: HomeFixtures.epoch, progress: 0, isFinished: false,
                              isUnfinished: false, remainingSeconds: nil, caption: .year(2011), canReveal: false)
        return (title, items[items.count - 1].url)
    }

    private func seedCandidate(_ r: Rig, title: HomeTitle) throws {
        let store = try #require(r.lib.library.artworkStore)
        let art = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450))
        try store.store(art, key: title.key, source: .online, provider: "tmdb", providerID: "555",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: title.displayTitle, matchedYear: 2011)
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        func seed<T: Codable & Sendable>(_ value: T, _ key: String) throws {
            let entry = TitleDetailCache.Entry(value: value, expiresAt: Date().addingTimeInterval(TitleDetailCache.lifetime))
            store.detailCache.write(try JSONEncoder().encode(entry), key: key, extension: "json", generation: store.currentGeneration)
        }
        try seed(TMDBTitleDetails(title: title.displayTitle, runtimeMinutes: 24, releaseDate: "2011-03-20"), "tv/555/\(language)")
        try seed(TMDBSeasonDetails(seasonNumber: 1, name: "S01", overview: nil, airDate: "2011-03-20", poster: nil, episodes: []),
                 "tv/555/\(language)/season/1")
        let filmTitle = title.displayTitle + " Ⅱ"
        try seed([TMDBMovieCandidate(id: "101", title: filmTitle, releaseDate: "2017-10-21", genreIDs: [16])],
                 "series-movies/555/\(language)")
        try seed(TMDBTitleDetails(title: filmTitle, runtimeMinutes: 135, releaseDate: "2017-10-21"), "movie/101/\(language)")
    }

    @Test func onlineUnitResolutionStartsOnlyAfterTheFirstAnswer() async throws {
        let r = try Rig(); defer { r.finish() }
        let (title, _) = try series(r, includeUnits: true)
        let model = TitleDetailModel(title: title, home: r.home)
        defer { model.stop() }
        await model.run()
        #expect(model.local.discoveredUnits.contains { $0.folderName == "雾港的回声" }) // l10n-ignore
        #expect(model.unitResolutionTask == nil)
        #expect(r.transport.count == 0)
        await r.home.turnOnOnlineMatching()
        await model.run()
        let work = try #require(model.unitResolutionTask)
        await work.value
    }

    @Test func boundedDurationProbeRechecksConsentWhenCandidatesArrive() async throws {
        for stillAnswered in [false, true] {
            let seen = OSAllocatedUnfairLock(initialState: [URL]())
            let r = try Rig(probe: { url in seen.withLock { $0.append(url) }; return 1440 })
            defer { r.finish() }
            let (title, unknown) = try series(r, includeUnits: false)
            try seedCandidate(r, title: title)
            await r.home.turnOnOnlineMatching()
            let model = TitleDetailModel(title: title, home: r.home)
            defer { model.stop() }
            var receivedCandidates = false
            // Simulate the notice version expiring between authorized candidate lookup and scheduling the probe.
            let watch = model.$movieCandidates.sink { candidates in
                guard !candidates.isEmpty else { return }
                receivedCandidates = true
                if !stillAnswered { r.prefs.value.onlinePosterNoticeVersion = 0 }
            }
            defer { watch.cancel() }
            await model.run()
            await model.movieCandidatesTask?.value
            await model.durationProbeTask?.value
            #expect(receivedCandidates)
            #expect(r.prefs.value.onlinePosterMatching && r.prefs.value.allowsOnlinePosterMatching == stillAnswered)
            #expect((model.durationProbeTask != nil) == stillAnswered)
            #expect(seen.withLock { $0.contains(unknown) } == stillAnswered)
        }
    }

    @Test func choosingAPreviouslySuggestedPosterExplainsPendingConsent() async throws {
        let r = try Rig(); defer { r.finish() }
        let title = try await r.title()
        let candidate = ArtworkSearchCandidate(service: .tmdb, providerID: "502", title: title.displayTitle, kind: .film,
                                              posterURL: try #require(URL(string: "https://example.invalid/poster")))
        let dialog = HomeMatchModel(title: title, backend: .live(home: r.home, title: title), suggestedCandidates: [candidate])
        await dialog.search()
        #expect(dialog.phase == .results && dialog.showsNoticeWithSuggestions)
        #expect(!(await dialog.choose(candidate)))
        #expect(dialog.errorText == TitleDetailText.noticeUnanswered)
        r.home.turnOffOnlineMatching()
        await r.home.settled()
        #expect(!(await dialog.choose(candidate)))
        #expect(dialog.errorText == TitleDetailText.matchingOff && !dialog.showsNoticeWithSuggestions)
        #expect(r.transport.count == 0)
    }

    @Test func answeringChangesTheOpenPageIdentityOnlyOnce() async throws {
        let r = try Rig(); defer { r.finish() }
        let title = try await r.title()
        func key() -> TitleDetailScreen.LoadKey {
            TitleDetailScreen.loadKey(for: title, posters: r.home.posters, preferences: r.prefs.value)
        }
        let pending = key()
        #expect(!pending.matching)
        let dialog = HomeMatchModel(title: title, backend: .live(home: r.home, title: title))
        await dialog.search()
        #expect(dialog.phase != .matchingOff)
        #expect(r.transport.count == 0)
        var pendingPage: TitleDetailEnrichment<TMDBTitleDetails>?
        for await state in r.home.titleDetail.movieDetails(movieID: "501") { pendingPage = state }
        #expect(pendingPage?.message != TitleDetailText.matchingOff)
        await dialog.turnOnMatching()
        let active = key()
        #expect(active.matching && active != pending)
        #expect(r.transport.count > 0)
        await r.home.turnOnOnlineMatching()
        #expect(key() == active)
    }
}
