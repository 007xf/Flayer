import AppKit
import Combine
import Testing
@testable import Flayer

/// Real file title, real Cinema factory + detail service; only the providers and their clock are faked.
@MainActor @Suite(.serialized) struct Cinema073OwnerConsentTests {
    private actor Transport: ArtworkTransport {
        private var calls: [ArtworkHTTPRequest] = []
        private var beforeTitleReply: (@Sendable () async -> Void)?
        let fallback = FakeArtworkTransport()

        func intercept(_ body: @escaping @Sendable () async -> Void) { beforeTitleReply = body }
        var paths: [String] { calls.map { $0.url.path } }
        var searches: [String] {
            calls.filter { $0.url.path.contains("/search/") || $0.url.path.hasSuffix("/search/shows") }
                .map { $0.service.rawValue + ":" + $0.url.path }.sorted()
        }
        func serviceCount(_ service: ArtworkService) -> Int { calls.filter { $0.service == service }.count }

        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            calls.append(request)
            switch request.url.path {
            case "/3/movie/71":
                let action = beforeTitleReply
                beforeTitleReply = nil
                await action?()
                // No embedded credits: a successful, still-consented lookup has to request them next.
                return .init(status: 200, body: FakeArtworkTransport.json([
                    "id": 71, "title": "晴空物语", "original_title": "晴空物语", // l10n-ignore
                    "original_language": "en", "overview": "Fixture overview.", "tagline": "Fixture."
                ]))
            case "/3/movie/71/credits":
                return .init(status: 200, body: FakeArtworkTransport.json(["id": 71, "cast": [], "crew": []]))
            case "/3/tv/71":
                let action = beforeTitleReply
                beforeTitleReply = nil
                await action?()
                return .init(status: 200, body: FakeArtworkTransport.json([
                    "id": 71, "name": "晴空物语", "original_name": "晴空物语", // l10n-ignore
                    "original_language": "en", "overview": "Fixture overview.",
                    "first_air_date": "2020-01-01",
                    "seasons": [["season_number": 1, "episode_count": 2], ["season_number": 2, "episode_count": 2]],
                    "credits": ["cast": [["id": 1, "name": "Fixture"]], "crew": [[String: Any]]()]
                ]))
            default:
                return try await fallback.send(request)
            }
        }
    }

    // The transport already supports intercepting an outstanding answer. No production test seam is needed.
    @MainActor
    private final class ReplyGate {
        private var open = false
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var entered = false

        func park() async {
            entered = true
            guard !open else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            open = true
            waiter?.resume()
            waiter = nil
        }
    }

    @MainActor
    private final class Rig {
        let scratch: HomeLibraryRig
        let prefs: FlayerPreferencesStore
        let transport: Transport
        let home: FlayerHomeService
        let title: HomeTitle
        let cinema: CinemaTitle
        let file: URL

        init(series: Bool = false) async throws {
            let scratch = try HomeLibraryRig(label: "cinema073-owner")
            self.scratch = scratch
            let name = series ? "晴空物语 S01E01.mkv" : "晴空物语 (2020).mkv" // l10n-ignore
            let folder = series ? scratch.root.appendingPathComponent("晴空物语 (2020)/第一季", isDirectory: true) : nil // l10n-ignore
            let row = try scratch.insert(name, daysAgo: 1, watched: true, folder: folder?.path)
            file = row.url
            try FileManager.default.createDirectory(at: row.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: row.url)
            if series {
                try Data().write(to: row.url.deletingLastPathComponent().appendingPathComponent("晴空物语 S01E02.mkv")) // l10n-ignore
            }
            let prefs = FlayerPreferencesStore(fileURL: scratch.root.appendingPathComponent("prefs.json"),
                                               mediaServerTokens: MemoryMediaServerTokenStore())
            self.prefs = prefs
            prefs.value.vodEnabled = true
            prefs.value.cinemaEnabled = true
            prefs.value.cinema.onlineEnrichment = false
            prefs.keepOnlinePosterMatching()
            let transport = Transport()
            self.transport = transport
            let online = OnlineArtworkService(transport: transport, clock: FakeArtworkClock(),
                keys: .fake(saved: OnlineFixtures.key), isSwitchOn: { true }, isolated: false, minimumInterval: 0)
            let home = FlayerHomeService(library: scratch.library, preferences: prefs, online: online,
                                        drives: RemoteDriveRegistry(), isPassive: false)
            self.home = home
            await home.settled()
            await home.model.refreshAndWait()
            let title = try #require(home.model.model.allTitles.first)
            self.title = title
            let entry = CinemaEntry(id: "sample-file", sourceID: "disk", mediaID: row.id, title: title.displayTitle,
                                    season: series ? 1 : nil, episode: series ? 1 : nil,
                                    isFilm: !series, identityKey: title.key, stableURL: row.url, duration: 3000, watched: true)
            cinema = CinemaTitle(id: "sample-cinema", title: title.displayTitle, year: 2020,
                                 category: series ? .series : .movie, entries: [entry])
        }

        func page() throws -> TitleDetailModel {
            try #require(CinemaDetailService().makeHomeDetailModel(for: cinema, homeService: home))
        }

        func addExistingMatchWithoutPoster() throws {
            let store = try #require(scratch.library.artworkStore)
            try store.lockMatch(key: title.key, provider: "tmdb", providerID: "71")
        }

        // Add a genuine sibling folder of episode-like units, before the first discovery of the page.
        func addUnitFolder(_ name: String) throws -> MediaTitleParser.UnitCompositeIdentity {
            let root = file.deletingLastPathComponent().deletingLastPathComponent()
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for number in 1...3 {
                let episode = "雾港的回声 S01E0\(number).mkv" // l10n-ignore
                try Data().write(to: directory.appendingPathComponent(episode))
            }
            let parsed = MediaTitleParser.parse(name: root.lastPathComponent, isFolder: true)
            return try #require(MediaTitleParser.unitCompositeIdentity(enclosingTitle: parsed.title,
                                                                     enclosingYear: parsed.year, subfolderName: name))
        }

        // Do not let a still-running poster or split pass outlive its synthetic library.
        // Observe the same idle state used by the other poster-store tests; no retry of any operation.
        func settleArtwork() async throws {
            try #require(await wait { home.posters.isIdle })
            await home.posters.waitForAutoSplits()
            await home.titleDetail.waitForAutoSplits()
            await home.posters.waitForFilmCollectionEnrichments()
            await home.titleDetail.waitForFilmCollectionWriteThroughs()
        }

        func finish() {
            home.model.reader.close()
            scratch.finish()
        }
    }

    @Test func disabledCinemaKeepsTheUnmatchedLocalFilmAndContactsNoProvider() async throws {
        let rig = try await Rig()
        defer { rig.finish() }
        let model = try rig.page()
        defer { model.stop() }
        #expect(rig.prefs.value.persistHistory && rig.prefs.value.allowsOnlinePosterMatching)
        #expect(model.poster == nil)
        let starts = rig.home.posters.pipelinesStarted
        await model.run()
        #expect(model.enrichment == .some(.none(.matchingOff)))
        #expect(model.local.files.contains { $0.url == rig.file && $0.watched })
        #expect(rig.home.posters.pipelinesStarted == starts)
        for service in ArtworkService.allCases { #expect(await rig.transport.serviceCount(service) == 0) }
    }

    @Test func togglingThisPageChangesItsLoadKeyAndResumesMatchedDetails() async throws {
        let rig = try await Rig()
        defer { rig.finish() }
        try rig.addExistingMatchWithoutPoster()
        let model = try rig.page()
        defer { model.stop() }
        let old = TitleDetailScreen.loadKey(for: rig.title, posters: rig.home.posters,
                                           preferences: rig.prefs.value, ownerAllowsLookup: model.ownerAllowsLookup())
        await model.run()
        #expect(await rig.transport.paths.isEmpty)
        rig.prefs.value.cinema.onlineEnrichment = true
        let new = TitleDetailScreen.loadKey(for: rig.title, posters: rig.home.posters,
                                           preferences: rig.prefs.value, ownerAllowsLookup: model.ownerAllowsLookup())
        #expect(old != new)
        await model.run()
        #expect(model.tmdb?.overview == "Fixture overview.")
        #expect(await rig.transport.paths.contains("/3/movie/71/credits"))
        try await rig.settleArtwork()
    }

    @Test func turningCinemaOffBeforeTheTitleReplyDiscardsThatReplyEvenWhenSharedLookupFinishes() async throws {
        let rig = try await Rig()
        defer { rig.finish() }
        try rig.addExistingMatchWithoutPoster()
        rig.prefs.value.cinema.onlineEnrichment = true
        // Isolate the already-issued shared title request from an independent wall lookup.
        rig.home.posters.isPassive = true
        let model = try rig.page()
        defer { model.stop() }
        let prefs = rig.prefs
        await rig.transport.intercept { @MainActor in prefs.value.cinema.onlineEnrichment = false }
        await model.run()
        // The now-shared service may finish its request (including credits) after owner revocation,
        // but the page must discard the response and start no further model-owned detail requests.
        let finishedPaths = await rig.transport.paths
        #expect(finishedPaths.first == "/3/movie/71")
        #expect(finishedPaths.contains("/3/movie/71/credits"))
        #expect(finishedPaths.allSatisfy { $0 == "/3/movie/71" || $0 == "/3/movie/71/credits" })
        #expect(model.tmdb == nil)
        #expect(model.enrichment == .some(.none(.matchingOff)))
        #expect(model.local.files.contains { $0.url == rig.file && $0.watched })
        // The owner's new load key will restart this model with consent withdrawn.
        await model.run()
        #expect(await rig.transport.paths == finishedPaths)
        #expect(model.tmdb == nil && model.enrichment == .some(.none(.matchingOff)))
    }

    @Test func ordinaryHomeStillAsksWhileCinemaIsOff() async throws {
        let rig = try await Rig()
        defer { rig.finish() }
        try rig.addExistingMatchWithoutPoster()
        // The stored match alone is enough for details. Isolate this assertion from unrelated wall work.
        rig.home.posters.isPassive = true
        let model = TitleDetailModel(title: rig.title, home: rig.home)
        defer { model.stop() }
        await model.run()
        #expect(await rig.transport.paths.contains("/3/movie/71/credits"))
        #expect(model.tmdb?.overview == "Fixture overview.")
    }

    @Test func enabledCinemaStartsTheSameColdPosterLookupAsHome() async throws {
        // Each surface gets a fresh cache for the identical file/title. The synthetic catalogs have
        // successful empty search results, proving the actual resolver reaches the providers.
        func openAndObserve(cinema: Bool) async throws -> [String] {
            let rig = try await Rig()
            defer { rig.finish() }
            rig.prefs.value.cinema.onlineEnrichment = true
            let model = try cinema ? rig.page() : TitleDetailModel(title: rig.title, home: rig.home)
            defer { model.stop() }
            #expect(model.poster == nil)
            #expect(await rig.transport.paths.isEmpty)
            let starts = rig.home.posters.pipelinesStarted
            await model.run()
            #expect(rig.home.posters.pipelinesStarted == starts + 1)
            try await rig.settleArtwork()
            let searches = await rig.transport.searches
            #expect(searches.contains("tmdb:/3/search/movie"))
            return searches
        }
        let home = try await openAndObserve(cinema: false)
        let cinema = try await openAndObserve(cinema: true)
        #expect(cinema == home)
    }

    @Test(arguments: [true, false])
    func discoveredSeriesStartsSharedDetailSplitPassOnlyWithOwnerConsent(enabled: Bool) async throws {
        let rig = try await Rig(series: true)
        defer { rig.finish() }
        rig.prefs.value.cinema.onlineEnrichment = enabled
        let model = try rig.page()
        defer { model.stop() }
        // Wrap the real Home evaluator, not a separate test-only service. The ordinary first-season
        // folder has no split candidate, so the eligible pass settles as ran with no writes.
        let evaluate = try #require(rig.home.titleDetail.evaluateAutoSplits)
        var calls: [(String, [ArtworkItem])] = []
        var results: [AutoSplitPassResult] = []
        rig.home.titleDetail.evaluateAutoSplits = { key, files in
            calls.append((key, files))
            let result = await evaluate(key, files)
            results.append(result)
            return result
        }
        await model.run()
        try await rig.settleArtwork()
        #expect(model.local.files.count == 2)
        #expect(calls.count == (enabled ? 1 : 0))
        if enabled {
            let call = try #require(calls.first)
            #expect(call.0 == rig.title.key)
            #expect(call.1.count == 2)
            #expect(results.count == 1 && results.first?.didRun == true)
        } else {
            #expect(await rig.transport.paths.isEmpty)
            #expect(results.isEmpty)
        }
    }

    @Test func offlineCinemaKeepsMatchedEpisodeLikeSpecialsGroupJustAsOfflineHomeDoes() async throws {
        let rig = try await Rig(series: true)
        defer { rig.finish() }
        let identity = try rig.addUnitFolder("OVA")
        #expect(identity.roleWord == .specials)
        let store = try #require(rig.scratch.library.artworkStore)
        try store.lockMatch(key: identity.compositeKey, provider: "tmdb", providerID: "72",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: []),
                            matchedTitle: "雾港的回声", confirmedTileWide: true) // l10n-ignore
        let cinema = try rig.page()
        defer { cinema.stop() }
        await cinema.run()
        let discovered = try #require(cinema.local.discoveredUnits.first { $0.compositeKey == identity.compositeKey })
        #expect(discovered.roleWord == .specials && discovered.classification == .episodeLike)
        #expect(cinema.completedSeasonLoads.contains(0))
        // A stored match in this folder is not the anchor's season 0; it remains a related group.
        let group = try #require(cinema.local.relatedSeries.first { $0.compositeKey == identity.compositeKey })
        #expect(group.tmdbSeriesID == "72" && group.episodes.count == 3)
        #expect(await rig.transport.paths.isEmpty)

        rig.home.turnOffOnlineMatching()
        await rig.home.settled()
        let home = TitleDetailModel(title: rig.title, home: rig.home)
        defer { home.stop() }
        await home.run()
        let ordinaryGroup = try #require(home.local.relatedSeries.first { $0.compositeKey == identity.compositeKey })
        #expect(group == ordinaryGroup)
        #expect(await rig.transport.paths.isEmpty)
    }

    @Test func enablingCinemaClearsOnlyItsOwnDenialBeforeTheHeldAnchorAnswer() async throws {
        let rig = try await Rig(series: true)
        defer { rig.finish() }
        let identity = try rig.addUnitFolder("雾港的回声") // l10n-ignore
        try rig.addExistingMatchWithoutPoster()
        rig.home.posters.isPassive = true // Isolate the anchor and unit requests from independent wall lookup.
        let model = try rig.page()
        defer { model.stop() }
        await model.run()
        #expect(model.enrichment == .some(.none(.matchingOff)))
        #expect(model.local.discoveredUnits.contains { $0.compositeKey == identity.compositeKey })

        var states: [TitleDetailEnrichment<TMDBTitleDetails>?] = []
        var sawUnitsAfterRestart = false
        let enrichmentWatch = model.$enrichment.dropFirst().sink { states.append($0) }
        let localWatch = model.$local.dropFirst().sink {
            if $0.discoveredUnits.contains(where: { $0.compositeKey == identity.compositeKey }) {
                sawUnitsAfterRestart = true
            }
        }
        defer { enrichmentWatch.cancel(); localWatch.cancel() }
        let gate = ReplyGate()
        await rig.transport.intercept { @MainActor in await gate.park() }
        rig.prefs.value.cinema.onlineEnrichment = true
        let loading = Task { await model.run() }
        defer { gate.release(); loading.cancel() }
        try #require(await wait { gate.entered && sawUnitsAfterRestart })
        // Nil must be published before the service says .loading, not after the held answer.
        // This makes the regression deterministic even if discovery and the loading state race.
        #expect(states.first == .some(nil))
        #expect(model.unitResolutionTask == nil)
        #expect(await rig.transport.searches.isEmpty)
        gate.release()
        await loading.value
        #expect(model.tmdb?.overview == "Fixture overview.")
        if let task = model.unitResolutionTask { await task.value }
    }

    @Test func enablingHomeKeepsItsServiceDenialUntilTheNormalStreamResponds() async throws {
        let rig = try await Rig()
        defer { rig.finish() }
        try rig.addExistingMatchWithoutPoster()
        rig.home.posters.isPassive = true
        rig.home.turnOffOnlineMatching()
        await rig.home.settled()
        let model = TitleDetailModel(title: rig.title, home: rig.home)
        defer { model.stop() }
        await model.run()
        #expect(model.enrichment == .some(.none(.matchingOff)))
        var states: [TitleDetailEnrichment<TMDBTitleDetails>?] = []
        let watch = model.$enrichment.dropFirst().sink { states.append($0) }
        defer { watch.cancel() }
        await rig.home.turnOnOnlineMatching()
        await model.run()
        #expect(states.first == .some(.loading))
        #expect(model.tmdb?.overview == "Fixture overview.")
    }

    @Test func revokingCinemaWhileDetailSplitWaitsForTheSameWallPassSkipsItsEvaluator() async throws {
        let rig = try await Rig(series: true)
        defer { rig.finish() }
        // The shared wall pass requires a folder-labelled second season and a fresh, unlocked TMDB match.
        let second = rig.file.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("第二季", isDirectory: true) // l10n-ignore
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        var wallTitle = rig.title
        for number in 1...2 {
            let name = "晴空物语 [0\(number)].mkv" // l10n-ignore
            let row = try rig.scratch.insert(name, daysAgo: 2, folder: second.path)
            try Data().write(to: row.url)
            let parsed = MediaTitleParser.parse(url: row.url)
            // The wall evaluator considers only files belonging to this exact anchor key.
            try #require(parsed.titleKey == wallTitle.key && parsed.episode == number)
            try #require(parsed.season == 2 && parsed.seasonFromFolder)
            wallTitle.items.append(HomeItem(id: row.id, url: row.url, title: name, season: 2, episode: number,
                                            duration: 3000, resumePosition: 0, watched: false,
                                            lastPlayed: HomeFixtures.epoch, sourceKey: wallTitle.key))
        }

        let store = try #require(rig.scratch.library.artworkStore)
        let poster = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3))
        _ = try store.store(poster, key: wallTitle.key, source: .online, provider: "tmdb", providerID: "71",
                            expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
                            matchedTitle: "晴空物语", matchedYear: 2020) // l10n-ignore
        let gate = ReplyGate()
        await rig.transport.intercept { @MainActor in await gate.park() }
        let collector = UpdateCollector(rig.home.posters, wallTitle)
        defer { gate.release(); collector.cancel() }
        try #require(rig.home.posters.onlineActive && !rig.home.posters.isPassive && rig.home.posters.recordsHistory)
        try #require(await wait { gate.entered && rig.home.posters.autoSplitPassesStarted == 1 })

        // Enter the real detail discovery stream while that same-key wall request is held.
        // This is the actual owner predicate from CinemaDetailService, and the real evaluator.
        rig.prefs.value.cinema.onlineEnrichment = true
        let cinema = try rig.page()
        let title = try #require(cinema.title)
        #expect(title.key == wallTitle.key)
        let evaluate = try #require(rig.home.titleDetail.evaluateAutoSplits)
        var evaluations = 0
        rig.home.titleDetail.evaluateAutoSplits = { key, files in
            evaluations += 1
            return await evaluate(key, files)
        }
        for await _ in rig.home.titleDetail.localDetailsUpdates(for: title, allowsAutoSplit: cinema.ownerAllowsLookup) {}
        try #require(rig.home.titleDetail.activeAutoSplitTaskCountForTesting == 1)
        #expect(evaluations == 0)
        rig.prefs.value.cinema.onlineEnrichment = false
        gate.release()
        await rig.home.titleDetail.waitForAutoSplits()
        await rig.home.posters.waitForAutoSplits()
        #expect(evaluations == 0)
        #expect(rig.home.titleDetail.activeAutoSplitTaskCountForTesting == 0)
        await collector.finish()
    }

    @Test(arguments: [true, false])
    func offlineCinemaKeepsReadyPosterInMemoryOrOnlyOnDisk(memory: Bool) async throws {
        let rig = try await Rig()
        defer { rig.finish() }
        let store = try #require(rig.scratch.library.artworkStore)
        if memory {
            rig.home.posters.seed(NSImage(size: NSSize(width: 48, height: 72)), forKey: rig.title.key)
        } else {
            let payload = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 48, height: 72))
            _ = try store.setUserImage(payload, key: rig.title.key)
        }
        let model = try rig.page()
        defer { model.stop() }
        if !memory { #expect(model.poster == nil) }
        await model.run()
        #expect(model.poster != nil)
        #expect(await rig.transport.paths.isEmpty)
        #expect(model.enrichment == .some(.none(.matchingOff)))
    }
}
