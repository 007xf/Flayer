import AppKit
import Foundation
import Testing
@testable import Flayer

/// An online provider that waits until the test lets it answer: the generated poster must not wait for it.
private final class GatedProvider: ArtworkProvider, @unchecked Sendable {
    let identifier = "tmdb"
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var count = 0
    var started: Int { lock.lock(); defer { lock.unlock() }; return count }

    func open() {
        lock.lock(); isOpen = true; let pending = waiters; waiters = []; lock.unlock()
        pending.forEach { $0.resume() }
    }

    func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
        lock.lock(); count += 1; lock.unlock()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen { lock.unlock(); continuation.resume() } else { waiters.append(continuation); lock.unlock() }
        }
        return ProviderPoster(data: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 9), provider: "tmdb", providerID: "9", expiresAt: nil)
    }
}

@MainActor
@Suite("Poster store", .serialized)
struct FlayerPosterStoreTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let artwork: ArtworkStore
        let resolver: ArtworkResolver
        let store: FlayerPosterStore
    }

    private func rig(providers: [any ArtworkProvider] = [], online: Bool = false, byteLimit: Int = FlayerPosterStore.defaultByteLimit,
                     concurrent: Int = FlayerPosterStore.defaultConcurrentPipelines, passive: Bool = false,
                     clock: @escaping @Sendable () -> Date = { Date() },
                     frameSampler: (@Sendable (URL, EmbeddedCoverTools) async -> PosterFrameOutcome)? = nil) throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("posterstore")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let artwork = try #require(library.artworkStore)
        var producer = ArtworkProducer(providers: providers, onlineEnabled: online, sampleFrames: frameSampler != nil)
        if let frameSampler { producer.localFrameSampler = frameSampler; producer.embeddedCover = { _, _ in nil } }
        let resolver = ArtworkResolver(store: artwork, producer: producer, clock: clock)
        let store = FlayerPosterStore(artworkStore: artwork, resolver: resolver, byteLimit: byteLimit, maximumConcurrentPipelines: concurrent, isPassive: passive, clock: clock)
        store.onlineActive = online
        return Rig(root: root, library: library, artwork: artwork, resolver: resolver, store: store)
    }

    private func finish(_ r: Rig) {
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private func title(_ name: String, in r: Rig, id: Int64 = 1) -> HomeTitle {
        let url = r.root.appendingPathComponent("media").appendingPathComponent(name)
        return HomeFixtures.model([HomeMediaRow(mediaID: id, url: url, libraryTitle: name, duration: 3000, lastPlayed: HomeFixtures.epoch, resumePosition: 900)]).allTitles[0]
    }

    // MARK: Order of arrival

    @Test func theGeneratedPosterComesFirstAndAnOnlineOneReplacesItWithoutTheTitleWaitingForTheNetwork() async throws {
        let provider = GatedProvider()
        let r = try rig(providers: [provider], online: true)
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        let collector = UpdateCollector(r.store, film)
        try #require(await wait { collector.updates.count == 1 })
        #expect(collector.updates[0].source == .generated, "the generated poster is shown while the service has not answered")
        #expect(await wait { provider.started == 1 }, "the services are asked after the first poster, not before")
        #expect(collector.updates.count == 1)
        provider.open()
        try #require(await wait { collector.updates.count == 2 })
        #expect(collector.updates[1].source == .online && collector.updates[1].revision > collector.updates[0].revision)
        await collector.finish()
    }

    @Test func aStoredPosterIsShownAtOnceAndANewViewGetsTheLatestOneWithoutNewWork() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        let image = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 4))
        try r.artwork.setUserImage(image, key: film.key)
        let first = UpdateCollector(r.store, film)
        try #require(await wait { first.updates.count == 1 })
        #expect(first.updates[0].source == .user)
        await first.finish()
        try #require(await wait { r.store.isIdle })
        let started = r.store.pipelinesStarted
        let second = UpdateCollector(r.store, film)
        #expect(await wait { second.updates.count == 1 } && second.updates[0].source == .user)
        #expect(r.store.pipelinesStarted == started + 1, "one run per appearance, and the resolver checks a title once per session")
        await second.finish()
    }

    @Test func withHistoryOffNothingIsIdentifiedGeneratedOrFetchedButAStoredPosterStillShows() async throws {
        let provider = GatedProvider()
        provider.open()
        let r = try rig(providers: [provider], online: true)
        defer { finish(r) }
        r.store.recordsHistory = false
        await r.resolver.setRecordsHistory(false)
        let shown = title("Quiet Salt (2020).mkv", in: r)
        let hidden = title("Paper Lanterns (2019).mkv", in: r, id: 2)
        try r.artwork.setUserImage(try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 4)), key: shown.key)
        let a = UpdateCollector(r.store, shown), b = UpdateCollector(r.store, hidden)
        try #require(await wait { a.updates.count == 1 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(b.updates.isEmpty)
        let stats = await r.resolver.statistics
        #expect(stats.runs == 0 && stats.networkRequests == 0 && provider.started == 0 && r.artwork.identityCount == 0)
        await a.finish(); await b.finish()
    }

    // MARK: Cancellation

    @Test func aTileThatDisappearsBeforeItsRunHasStartedNeverStartsIt() async throws {
        let r = try rig(concurrent: 1)
        defer { finish(r) }
        let a = UpdateCollector(r.store, title("Quiet Salt (2020).mkv", in: r, id: 1))
        let b = UpdateCollector(r.store, title("Paper Lanterns (2019).mkv", in: r, id: 2))
        let c = UpdateCollector(r.store, title("Deep Orchard (2017).mkv", in: r, id: 3))
        b.cancel(); c.cancel()
        try #require(await wait { a.updates.count == 1 })
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(r.store.pipelinesStarted == 1 && b.updates.isEmpty && c.updates.isEmpty)
        let stats = await r.resolver.statistics
        #expect(stats.runs == 1, "the resolver only worked for the title that is still wanted")
        await a.finish()
    }

    @Test func moreTitlesThanCanRunAtOnceAllRunOneAfterAnother() async throws {
        let r = try rig(concurrent: 1)
        defer { finish(r) }
        let names = ["Quiet Salt (2020).mkv", "Paper Lanterns (2019).mkv", "Deep Orchard (2017).mkv"]
        let collectors = names.enumerated().map { UpdateCollector(r.store, title($0.element, in: r, id: Int64($0.offset + 1))) }
        #expect(await wait { collectors.allSatisfy { $0.updates.count == 1 } })
        #expect(r.store.pipelinesStarted == 3)
        for collector in collectors { await collector.finish() }
    }

    // MARK: Decoding and memory

    @Test func postersAreDecodedAtTheRequestedPixelSizeAndSharedBetweenViews() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        let a = UpdateCollector(r.store, film, width: 150), b = UpdateCollector(r.store, film, width: 150)
        try #require(await wait { a.updates.count == 1 && b.updates.count == 1 })
        #expect(r.store.decodes == 1, "two views of one title at one size decode once")
        let image = a.updates[0].image
        #expect(image.size.height <= 226 && image.size.height >= 224 && image.size.width >= 148 && image.size.width <= 151, "150 x 225 pixels, not the stored 600 x 900")
        let large = UpdateCollector(r.store, film, width: 300)
        try #require(await wait { large.updates.count == 1 })
        #expect(large.updates[0].image.size.height > image.size.height && r.store.decodes == 2)
        await a.finish(); await b.finish(); await large.finish()
    }

    @Test func decodedImagesStayUnderTheByteLimit() async throws {
        let limit = 150 * 225 * 4 * 3 + 100   // three posters of 150 x 225
        let r = try rig(byteLimit: limit)
        defer { finish(r) }
        let names = (1...8).map { "Invented Film \($0 * 13) (20\(10 + $0)).mkv" }
        let collectors = names.enumerated().map { UpdateCollector(r.store, title($0.element, in: r, id: Int64($0.offset + 1))) }
        #expect(await wait { collectors.allSatisfy { $0.updates.count >= 1 } })
        #expect(r.store.cache.totalBytes <= limit && r.store.cache.count <= 4, "\(r.store.cache.count) images, \(r.store.cache.totalBytes) bytes")
        for collector in collectors { await collector.finish() }
    }

    @Test func theCacheEvictsTheLeastRecentlyUsedFirstAndKeepsNothingLargerThanItself() {
        let cache = PosterImageCache(byteLimit: 1_000)
        func key(_ name: String) -> PosterImageKey { PosterImageKey(path: name, pixelWidth: 100) }
        let image = NSImage(size: NSSize(width: 1, height: 1))
        cache.insert(image, cost: 400, for: key("a"))
        cache.insert(image, cost: 400, for: key("b"))
        _ = cache.image(for: key("a"))                // a is now more recent than b
        cache.insert(image, cost: 400, for: key("c"))
        #expect(cache.image(for: key("b")) == nil && cache.image(for: key("a")) != nil && cache.image(for: key("c")) != nil)
        #expect(cache.totalBytes == 800 && cache.count == 2)
        cache.insert(image, cost: 1_001, for: key("huge"))
        #expect(cache.image(for: key("huge")) == nil && cache.totalBytes == 800)
        cache.insert(image, cost: 100, for: key("a"))   // replacing an entry replaces its cost
        #expect(cache.totalBytes == 500)
        cache.removeAll()
        #expect(cache.count == 0 && cache.totalBytes == 0)
    }

    @Test func theDecodeSizeKeepsEveryPixelTheTileCanShowAndNeverEnlarges() {
        let table: [(w: Int, h: Int, target: Int, expected: Int)] = [
            (600, 900, 324, 486), (600, 900, 150, 225), (600, 900, 600, 900), (600, 900, 1_200, 900),
            (900, 600, 324, 729),      // landscape: cut to the tile's height, so more pixels are needed
            (1_000, 1_000, 200, 300), (100, 150, 324, 150), (0, 0, 100, 150),
        ]
        for row in table { #expect(PosterDecoder.maximumPixelSize(imageWidth: row.w, imageHeight: row.h, pixelWidth: row.target) == row.expected, "\(row.w)x\(row.h) at \(row.target)") }
    }

    // MARK: Clears, seeding, restarts

    @Test func aClearOfTheArtworkDropsTheDecodedImagesAndRunsTheTitlesAgain() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        let a = UpdateCollector(r.store, film)
        try #require(await wait { a.updates.count == 1 })
        #expect(r.store.cache.count == 1)
        r.artwork.clearCache()
        let b = UpdateCollector(r.store, title("Paper Lanterns (2019).mkv", in: r, id: 2))   // any new request notices the clear
        #expect(r.store.cache.count == 0, "the clear was noticed by the first request after it")
        try #require(await wait { a.updates.count == 2 && b.updates.count == 1 }, "the title on screen got a poster again")
        #expect(a.updates[1].revision > a.updates[0].revision)
        await a.finish(); await b.finish()
    }

    @Test func aSeededImageIsServedAndNoWorkStartsInAPassiveStore() async throws {
        let r = try rig(passive: true)
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        r.store.seed(NSImage(size: NSSize(width: 20, height: 30)), forKey: film.key)
        let seeded = UpdateCollector(r.store, film)
        let plain = UpdateCollector(r.store, title("Paper Lanterns (2019).mkv", in: r, id: 2))
        try #require(await wait { seeded.updates.count == 1 })
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(plain.updates.isEmpty && r.store.pipelinesStarted == 0 && r.store.decodes == 0)
        let stats = await r.resolver.statistics
        #expect(stats.runs == 0)
        await seeded.finish(); await plain.finish()
    }

    @Test func aTitleThatDecidedDifferentlyIsRunAgainAndTheNewPosterArrives() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        let collector = UpdateCollector(r.store, film)
        #expect(await wait { collector.updates.count == 1 } && collector.updates[0].source == .generated)
        try r.artwork.setUserImage(try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 6)), key: film.key)
        #expect(r.store.decisions[film.key] == nil)
        r.store.invalidate(key: film.key)
        #expect(r.store.decisions[film.key] == 1 && r.store.decisions.count == 1, "only the decided title counts")
        try #require(await wait { collector.updates.count == 2 })
        #expect(collector.updates[1].source == .user)
        await collector.finish()
    }

    @Test func aPlaybackFrameUpdatesTheSamePosterStreamAndHistoryClearFinishesIt() async throws {
        let r = try rig()
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        var updates = r.store.updates(for: film, pixelWidth: 150).makeAsyncIterator()
        let placeholderUpdate = await updates.next()
        let placeholder = try #require(placeholderUpdate)
        let before = try #require(r.artwork.record(forKey: film.key))
        #expect(placeholder.source == .generated && ArtworkFrameAttempt.isTitleOnly(before))

        let width = 96, height = 54
        let pixels = (0..<(width * height)).flatMap { index -> [UInt8] in
            (index % width < width / 2) ? [210, 155, 55] : [45, 100, 180]
        }
        let frame = try #require(RGBFrame(width: width, height: height, pixels: pixels))
        let accepted = await r.resolver.offerPlaybackFrame(frame, for: film.resumeItem.url, generation: r.artwork.currentGeneration)
        try #require(accepted)
        r.store.playbackFrameAvailable(for: film.resumeItem.url)
        let frameUpdate = await updates.next()
        let update = try #require(frameUpdate)
        let after = try #require(r.artwork.record(forKey: film.key))
        #expect(update.source == .generated && update.revision > placeholder.revision)
        #expect(after.fileName != before.fileName && !ArtworkFrameAttempt.isTitleOnly(after))

        r.library.clearHistory()
        r.store.discardHistory()
        let end = await updates.next()
        #expect(end == nil)
        #expect(r.artwork.record(forKey: film.key) == nil && r.store.cache.count == 0)
    }

    @Test func theAbstractPlaceholderComesFirstAndTheSampledFrameReplacesItWithoutAPlaybackWake() async throws {
        let calls = SampleCounter()
        let picture = RGBFrame(width: 96, height: 54, pixels: (0..<(96 * 54)).flatMap { index -> [UInt8] in
            index % 96 < 48 ? [45, 100, 180] : [210, 155, 55]
        })!
        let r = try rig(frameSampler: { _, _ in
            calls.increment()
            return .chosen(PosterFrameChoice(frame: picture, position: 2, score: PosterFrameScorer.score(picture), handling: .sdr, candidates: []))
        })
        defer { finish(r) }
        let film = title("Quiet Salt (2020).mkv", in: r)
        let collector = UpdateCollector(r.store, film)
        try #require(await wait { collector.updates.count == 2 })
        #expect(collector.updates[0].source == .generated && collector.updates[1].source == .generated)
        #expect(collector.updates[1].revision > collector.updates[0].revision)
        let record = try #require(r.artwork.record(forKey: film.key))
        #expect(record.sourceStamp.last == "f" && !ArtworkFrameAttempt.isTitleOnly(record))
        #expect(calls.value == 1, "the first pass only draws the placeholder; one later pass samples")
        await collector.finish()
    }

    // MARK: Automatic folder-season split follow-up (T1, R1, T6)

    private func f1SeriesTitle(in r: Rig, folder: String = "动漫/（2009）晴空物语", s2NamePrefix: String = "Sky Tale 2") -> HomeTitle {
        let dir = r.root.appendingPathComponent(folder)
        let rows: [HomeMediaRow] = [
            HomeMediaRow(mediaID: 1, url: dir.appendingPathComponent("第一季/Sky Tale S1 [01].mkv"), libraryTitle: "Sky Tale S1 [01]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-4 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 2, url: dir.appendingPathComponent("第一季/Sky Tale S1 [02].mkv"), libraryTitle: "Sky Tale S1 [02]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-3 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 3, url: dir.appendingPathComponent("第二季/\(s2NamePrefix) [01].mkv"), libraryTitle: "\(s2NamePrefix) [01]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-2 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 4, url: dir.appendingPathComponent("第二季/\(s2NamePrefix) [02].mkv"), libraryTitle: "\(s2NamePrefix) [02]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-1 * 86_400), resumePosition: 100),
        ]
        return HomeFixtures.model(rows).allTitles[0]
    }

    private func seedTMDBAnchor(_ r: Rig, key: String, id: String = "100", title: String = "晴空物语", year: Int = 2009) throws {
        let image = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3))
        try r.artwork.store(image, key: key, source: .online, provider: "tmdb", providerID: id,
                            expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: title, matchedYear: year)
    }

    @Test func posterStoreAutoSplitRunsOncePerSignatureSkipsConventionalAndSplitUnitsAndRetriesSkippedPass() async throws {
        let transport = PosterSplitTransport()
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: service.providers(), online: true)
        defer { finish(r) }

        let anchor = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: anchor.key)

        var discovered: [[SeriesUnitDecision]] = []
        r.store.onUnitDecisionsChanged = { discovered.append($0.splits) }

        // R1: while the resolver's online flag is off (skipped pass), the signature must NOT be marked checked.
        await r.resolver.setOnlineEnabled(false)
        let skippedCollector = UpdateCollector(r.store, anchor)
        try #require(await wait { skippedCollector.updates.count == 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await skippedCollector.finish()
        #expect(discovered.isEmpty && transport.apiRequestCount == 0, "skipped pass sends nothing and records no split")
        #expect(r.artwork.unitDecision(anchorKey: anchor.key, season: 2) == nil)

        // Once the resolver is online again, re-subscribing with the exact same signature retries and splits.
        await r.resolver.setOnlineEnabled(true)
        let first = UpdateCollector(r.store, anchor)
        try #require(await wait { first.updates.count == 1 })
        try #require(await wait { !discovered.isEmpty })
        await r.store.waitForAutoSplits()
        await first.finish()
        try #require(await wait { r.store.isIdle })

        #expect(discovered.count == 1 && discovered[0].count == 1)
        #expect(discovered[0][0].anchorKey == anchor.key && discovered[0][0].season == 2 && discovered[0][0].decision == .split)
        #expect(r.artwork.unitDecision(anchorKey: anchor.key, season: 2)?.providerID == "200")
        let requestsAfterFirst = transport.apiRequestCount
        #expect(requestsAfterFirst > 0)

        // Same signature on a second appearance does NOT run a second split pass.
        let second = UpdateCollector(r.store, anchor)
        try #require(await wait { second.updates.count == 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await second.finish()
        #expect(transport.apiRequestCount == requestsAfterFirst && discovered.count == 1, "unchanged signature skips split pass")

        // Conventional layout (explicit S02E01 in file names) makes zero split requests.
        let convDir = r.root.appendingPathComponent("Show (2011)")
        let convTitle = HomeFixtures.model([
            HomeMediaRow(mediaID: 21, url: convDir.appendingPathComponent("Season 1/Show S01E01.mkv"), libraryTitle: "Show S01E01",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-2 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 22, url: convDir.appendingPathComponent("Season 2/Show S02E01.mkv"), libraryTitle: "Show S02E01",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-1 * 86_400), resumePosition: 100),
        ]).allTitles[0]
        try seedTMDBAnchor(r, key: convTitle.key, id: "500", title: "Show", year: 2011)
        let convCollector = UpdateCollector(r.store, convTitle)
        try #require(await wait { convCollector.updates.count == 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await convCollector.finish()
        #expect(transport.apiRequestCount == requestsAfterFirst, "conventional S02E01 layout triggers no split pass")

        // A split unit tile (`K#s2`) never triggers a split pass either.
        var splitRow = HomeMediaRow(mediaID: 31, url: r.root.appendingPathComponent("动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv"),
                                    libraryTitle: "Sky Tale 2 [01]", duration: 1440, lastPlayed: HomeFixtures.epoch, resumePosition: 100)
        splitRow.unitDecision = r.artwork.unitDecision(anchorKey: anchor.key, season: 2)
        let unitTile = try #require(HomeFixtures.model([splitRow]).allTitles.first { $0.isSplitUnit })
        try seedTMDBAnchor(r, key: unitTile.key, id: "200", title: "晴空物语2", year: 2013)
        let unitCollector = UpdateCollector(r.store, unitTile)
        try #require(await wait { unitCollector.updates.count == 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await unitCollector.finish()
        #expect(transport.apiRequestCount == requestsAfterFirst, "split unit tiles never run the auto-split pass")
    }

    @Test func slowAutoSplitPassDoesNotBlockAnotherTilesPosterPipelineSlot() async throws {
        let transport = PosterSplitTransport(gateAnchorDetails: true)
        defer { transport.openAnchorGate() }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        // Only ONE poster pipeline slot: if the split pass ran inside the slot, tile B would stall until the gate opens.
        let r = try rig(providers: service.providers(), online: true, concurrent: 1)
        defer { finish(r) }

        let seriesA = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: seriesA.key)
        let filmB = title("Paper Lanterns (2019).mkv", in: r, id: 99)
        let userImg = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 5))
        try r.artwork.setUserImage(userImg, key: filmB.key)

        var discovered: [SeriesUnitDecision] = []
        r.store.onUnitDecisionsChanged = { discovered.append(contentsOf: $0.splits) }

        let collectorA = UpdateCollector(r.store, seriesA)
        try #require(await wait { collectorA.updates.count == 1 })
        // Wait until tile A's follow-up split pass is actively blocked inside `/3/tv/100`.
        try #require(await wait { transport.anchorDetailRequests == 1 })

        // Subscribe tile B while tile A's split pass is still blocked on the gate.
        let collectorB = UpdateCollector(r.store, filmB)
        #expect(await wait { collectorB.updates.count == 1 }, "tile B finishes its poster pipeline while tile A's split pass is blocked")
        #expect(collectorB.updates.first?.source == .user)
        #expect(discovered.isEmpty, "tile A's split pass is still gated")

        // Release the gate and confirm tile A's split pass finishes cleanly.
        transport.openAnchorGate()
        await r.store.waitForAutoSplits()
        #expect(discovered.count == 1 && r.artwork.unitDecision(anchorKey: seriesA.key, season: 2)?.decision == .split)
        await collectorA.finish()
        await collectorB.finish()
    }

    @Test func autoSplitFollowUpPassesAreCappedAtTwoConcurrentInFIFOOrder() async throws {
        // N8: follow-up auto-split passes are capped at 2 concurrent across keys and drain in FIFO order.
        let transport = QueuedAutoSplitTransport()
        defer { transport.releaseAll() }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: service.providers(), online: true, concurrent: 4)
        defer { finish(r) }

        let specs: [(folder: String, prefix: String, id: Int, title: String, year: Int)] = [
            ("动漫/（2009）晴空物语", "Sky Tale 2", 100, "晴空物语", 2009),
            ("动漫/（2011）雾港的回声", "Harbor Echo 2", 101, "雾港的回声", 2011),
            ("动漫/（2013）时轨之门", "Time Gate 2", 102, "时轨之门", 2013),
            ("动漫/（2015）灯塔的约定", "Lighthouse Promise 2", 103, "灯塔的约定", 2015),
        ]
        var collectors: [UpdateCollector] = []
        for (idx, spec) in specs.enumerated() {
            let dir = r.root.appendingPathComponent(spec.folder)
            let base = Int64(idx * 10 + 1)
            let rows: [HomeMediaRow] = [
                HomeMediaRow(mediaID: base, url: dir.appendingPathComponent("第一季/\(spec.title) S1 [01].mkv"), libraryTitle: "\(spec.title) S1 [01]",
                             duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-3 * 86_400), resumePosition: 100),
                HomeMediaRow(mediaID: base + 1, url: dir.appendingPathComponent("第二季/\(spec.prefix) [01].mkv"), libraryTitle: "\(spec.prefix) [01]",
                             duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-2 * 86_400), resumePosition: 100),
                HomeMediaRow(mediaID: base + 2, url: dir.appendingPathComponent("第二季/\(spec.prefix) [02].mkv"), libraryTitle: "\(spec.prefix) [02]",
                             duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-1 * 86_400), resumePosition: 100),
            ]
            let tile = HomeFixtures.model(rows).allTitles[0]
            try seedTMDBAnchor(r, key: tile.key, id: "\(spec.id)", title: spec.title, year: spec.year)
            // Subscribe one by one and wait for each fast cached poster pipeline to complete so follow-up passes queue in FIFO order.
            let collector = UpdateCollector(r.store, tile)
            try #require(await wait { collector.updates.count >= 1 })
            try #require(await wait { r.store.isIdle })
            collectors.append(collector)
        }

        // Only the first 2 keys may enter TMDB simultaneously; the 3rd and 4th stay queued.
        try #require(await wait { transport.arrivedIDs.count == 2 })
        #expect(transport.arrivedIDs == [100, 101])
        #expect(transport.inFlight == 2 && transport.maxInFlight == 2)

        // Releasing 100 must admit 102 (FIFO, before 103), still capped at 2 concurrent.
        transport.release(id: 100)
        try #require(await wait { transport.arrivedIDs.count == 3 })
        #expect(transport.arrivedIDs == [100, 101, 102])
        #expect(transport.maxInFlight == 2)

        // Releasing 101 admits 103.
        transport.release(id: 101)
        try #require(await wait { transport.arrivedIDs.count == 4 })
        #expect(transport.arrivedIDs == [100, 101, 102, 103])
        #expect(transport.maxInFlight == 2)

        transport.release(id: 102)
        transport.release(id: 103)
        await r.store.waitForAutoSplits()
        #expect(transport.maxInFlight == 2 && r.store.autoSplitPassesStarted == 4)
        for collector in collectors { await collector.finish() }
    }

    @Test func failedFetchAutoSplitBacksOffForTenMinutesAndRetriesAfterCooldown() async throws {
        // N9 + C1: a failed/offline TMDB fetch returns `.incomplete` (`didRun == false`). The store does NOT repeat
        // the same key + file set immediately or before 10 minutes have elapsed on the injected clock, then retries
        // once the 10-minute cooldown expires and writes the split.
        let transport = PosterSplitTransport(offline: true)
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: service.providers(), online: true, clock: { clock.now() })
        defer { finish(r) }

        let anchor = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: anchor.key)
        var discovered: [SeriesUnitDecision] = []
        r.store.onUnitDecisionsChanged = { discovered.append(contentsOf: $0.splits) }

        let first = UpdateCollector(r.store, anchor)
        try #require(await wait { first.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await first.finish()
        #expect(r.store.autoSplitPassesStarted == 1)
        #expect(discovered.isEmpty && r.artwork.unitDecision(anchorKey: anchor.key, season: 2) == nil)

        // Network returns immediately and at 9m 59s: still within the 10-minute backoff, so no retry runs.
        transport.setOffline(false)
        let immediate = UpdateCollector(r.store, anchor)
        try #require(await wait { immediate.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await immediate.finish()
        #expect(r.store.autoSplitPassesStarted == 1 && discovered.isEmpty, "C1: no immediate retry before 10-minute cooldown")

        clock.advance(seconds: 9 * 60 + 59)
        let beforeExpiry = UpdateCollector(r.store, anchor)
        try #require(await wait { beforeExpiry.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await beforeExpiry.finish()
        #expect(r.store.autoSplitPassesStarted == 1 && discovered.isEmpty, "C1: still backed off at 9m59s")

        // At 10m00s cooldown expires: re-subscribing the same signature retries and writes the split.
        clock.advance(seconds: 1)
        let afterCooldown = UpdateCollector(r.store, anchor)
        try #require(await wait { afterCooldown.updates.count >= 1 })
        try #require(await wait { !discovered.isEmpty })
        await r.store.waitForAutoSplits()
        await afterCooldown.finish()
        #expect(r.store.autoSplitPassesStarted == 2)
        #expect(discovered.count == 1 && r.artwork.unitDecision(anchorKey: anchor.key, season: 2)?.providerID == "200")
    }

    @Test func incompleteAutoSplitRetriesImmediatelyAfterOnlineConfigurationChanged() async throws {
        // C1: changing online configuration clears incomplete auto-split backoff immediately without waiting 10 minutes.
        let transport = PosterSplitTransport(offline: true)
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: service.providers(), online: true, clock: { clock.now() })
        defer { finish(r) }

        let anchor = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: anchor.key)
        var discovered: [SeriesUnitDecision] = []
        r.store.onUnitDecisionsChanged = { discovered.append(contentsOf: $0.splits) }

        let collector = UpdateCollector(r.store, anchor)
        try #require(await wait { collector.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        #expect(r.store.autoSplitPassesStarted == 1 && discovered.isEmpty)

        // Back online after 1 minute (well under 10 minutes): onlineConfigurationChanged() clears backoff and retries at once.
        transport.setOffline(false)
        clock.advance(seconds: 60)
        r.store.onlineConfigurationChanged()
        try #require(await wait { !discovered.isEmpty })
        await r.store.waitForAutoSplits()
        #expect(r.store.autoSplitPassesStarted == 2)
        #expect(discovered.count == 1 && r.artwork.unitDecision(anchorKey: anchor.key, season: 2)?.providerID == "200")
        await collector.finish()
    }

    @Test func providerUnavailableAutoSplitBacksOffForTenMinutesAndRetriesAfterCooldown() async throws {
        // C1(b): when the provider reports unavailable (both `UnitFetchResult.providerUnavailable == true` with zero
        // error thrown, and HTTP 401 disabling `TMDBClient` -> `ArtworkOnlineError.unavailable`, NOT a transport error),
        // the pass is `.incomplete` and backs off for 10 minutes on the injected clock before retrying.
        let directAnchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "晴空物语|2009", folderTitle: "晴空物语", folderYear: 2009,
            tmdbTitle: "晴空物语", tmdbYear: 2009, tmdbSeasons: [],
            anchorMedia: .tv, provider: "tmdb", tmdbID: "100", genreIDs: [16]
        )
        let directCandidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009", season: 2,
            files: [
                .init(episode: 1, seasonFromFolder: true, alternateTitle: "Sky Tale 2"),
                .init(episode: 2, seasonFromFolder: true, alternateTitle: "Sky Tale 2")
            ]
        )
        let unavailableFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in .init([], didSendRequest: false, providerUnavailable: true) },
            fetchAnchorSeasons: { _ in .init([], didSendRequest: false, providerUnavailable: true) },
            isAllowed: { true }
        )
        let directOutput = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: directAnchor, candidates: [directCandidate], fetchers: unavailableFetchers
        )
        #expect(directOutput.incomplete, "providerUnavailable == true (no throw) must mark folder-season pass incomplete")

        // End-to-end through FlayerPosterStore: HTTP 401 turns TMDBClient unavailable (`isAvailable == false`) without a transport error.
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let unavailableTransport = PosterSplitTransport(unauthorized: true)
        let unavailableService = OnlineArtworkService.fake(transport: unavailableTransport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: unavailableService.providers(), online: true, clock: { clock.now() })
        defer { finish(r) }

        let anchor = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: anchor.key)
        var discovered: [SeriesUnitDecision] = []
        r.store.onUnitDecisionsChanged = { (result: AutoSplitPassResult) in discovered.append(contentsOf: result.splits) }

        let first = UpdateCollector(r.store, anchor)
        try #require(await wait { first.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await first.finish()
        #expect(r.store.autoSplitPassesStarted == 1 && unavailableTransport.anchorDetailRequests >= 1)
        #expect(discovered.isEmpty && r.artwork.unitDecision(anchorKey: anchor.key, season: 2) == nil)

        // Provider becomes available again (fresh healthy client, no onlineConfigurationChanged): 10-minute backoff holds at t+0 and t+9m59s.
        let healthyTransport = PosterSplitTransport()
        let healthyService = OnlineArtworkService.fake(transport: healthyTransport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        await r.resolver.setProviders(healthyService.providers())

        let immediate = UpdateCollector(r.store, anchor)
        try #require(await wait { immediate.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await immediate.finish()
        #expect(r.store.autoSplitPassesStarted == 1 && discovered.isEmpty, "provider-unavailable incomplete pass must back off")

        clock.advance(seconds: 9 * 60 + 59)
        let beforeExpiry = UpdateCollector(r.store, anchor)
        try #require(await wait { beforeExpiry.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        await r.store.waitForAutoSplits()
        await beforeExpiry.finish()
        #expect(r.store.autoSplitPassesStarted == 1 && discovered.isEmpty, "still backed off at 9m59s")

        // At 10m00s cooldown expires: retries and splits.
        clock.advance(seconds: 1)
        let afterCooldown = UpdateCollector(r.store, anchor)
        try #require(await wait { afterCooldown.updates.count >= 1 })
        try #require(await wait { !discovered.isEmpty })
        await r.store.waitForAutoSplits()
        await afterCooldown.finish()
        #expect(r.store.autoSplitPassesStarted == 2)
        #expect(discovered.count == 1 && r.artwork.unitDecision(anchorKey: anchor.key, season: 2)?.providerID == "200")
    }

    @Test func newerFileSetArrivingWhileAutoSplitPassUnwindsIsEvaluatedOnceOldPassEnds() async throws {
        // N11: when a newer file set arrives for key K while an older follow-up pass for K is still running/unwinding,
        // the store cancels the older pass, remembers the replacement, and runs it once the older pass finishes unwinding.
        let transport = PosterSplitTransport(gateAnchorDetails: true)
        defer { transport.openAnchorGate() }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: service.providers(), online: true)
        defer { finish(r) }

        let titleA = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: titleA.key)
        var discovered: [SeriesUnitDecision] = []
        r.store.onUnitDecisionsChanged = { discovered.append(contentsOf: $0.splits) }

        let collectorA = UpdateCollector(r.store, titleA)
        try #require(await wait { collectorA.updates.count >= 1 })
        try #require(await wait { transport.anchorDetailRequests == 1 })

        // Build a newer HomeTitle for the same key with an additional season-2 episode (different signature).
        let dir = r.root.appendingPathComponent("动漫/（2009）晴空物语")
        let titleB = HomeFixtures.model([
            HomeMediaRow(mediaID: 1, url: dir.appendingPathComponent("第一季/Sky Tale S1 [01].mkv"), libraryTitle: "Sky Tale S1 [01]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-5 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 2, url: dir.appendingPathComponent("第一季/Sky Tale S1 [02].mkv"), libraryTitle: "Sky Tale S1 [02]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-4 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 3, url: dir.appendingPathComponent("第二季/Sky Tale 2 [01].mkv"), libraryTitle: "Sky Tale 2 [01]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-3 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 4, url: dir.appendingPathComponent("第二季/Sky Tale 2 [02].mkv"), libraryTitle: "Sky Tale 2 [02]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-2 * 86_400), resumePosition: 100),
            HomeMediaRow(mediaID: 5, url: dir.appendingPathComponent("第二季/Sky Tale 2 [03].mkv"), libraryTitle: "Sky Tale 2 [03]",
                         duration: 1440, lastPlayed: HomeFixtures.epoch.addingTimeInterval(-1 * 86_400), resumePosition: 100),
        ]).allTitles[0]
        #expect(titleB.key == titleA.key)

        // Subscribe titleB while pass 1 is still blocked inside `/3/tv/100` (holding ArtworkResolver.splitPassRunning).
        let collectorB = UpdateCollector(r.store, titleB)
        try #require(await wait { collectorB.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        #expect(r.store.autoSplitPassesStarted == 1, "replacement must wait until the cancelled pass finishes unwinding")

        // Release the gate: cancelled pass 1 exits without writing a split, then replacement pass 2 runs and splits.
        transport.openAnchorGate()
        await r.store.waitForAutoSplits()
        #expect(r.store.autoSplitPassesStarted == 2, "replacement pass must start after the older pass unwinds")
        #expect(discovered.count == 1 && r.artwork.unitDecision(anchorKey: titleA.key, season: 2)?.providerID == "200")
        await collectorA.finish()
        await collectorB.finish()
    }

    @Test func cancelledAutoSplitPassThatAlreadyWroteSplitStillAnnounces() async throws {
        // N12: if a follow-up auto-split task is cancelled after `saveUnitDecision` already committed (while fetching
        // the unit's poster image), `onUnitDecisionsChanged` must still fire so Home refreshes and never goes stale.
        let transport = PosterSplitTransport(gateImages: true)
        defer { transport.openImageGate() }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let r = try rig(providers: service.providers(), online: true)
        defer { finish(r) }

        let anchor = f1SeriesTitle(in: r)
        try seedTMDBAnchor(r, key: anchor.key)
        var announced: [AutoSplitPassResult] = []
        r.store.onUnitDecisionsChanged = { announced.append($0) }

        let collector = UpdateCollector(r.store, anchor)
        try #require(await wait { collector.updates.count >= 1 })
        try #require(await wait { r.store.isIdle })
        // Wait until the split decision has committed and the pass is blocked downloading the unit's poster image.
        try #require(await wait { transport.imageRequestCount == 1 })
        #expect(r.artwork.unitDecision(anchorKey: anchor.key, season: 2)?.providerID == "200")

        // Unsubscribe first so `invalidate(key:)` cancels the running pass without launching a replacement pass.
        await collector.finish()
        r.store.invalidate(key: anchor.key)
        transport.openImageGate()
        await r.store.waitForAutoSplits()

        #expect(r.store.autoSplitPassesStarted == 1)
        #expect(announced.count == 1 && announced[0].splits.count == 1 && announced[0].splits[0].providerID == "200",
                "N12: a pass that committed splits before cancellation must still notify Home")
    }
}

private final class QueuedAutoSplitTransport: ArtworkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var arrived: [Int] = []
    private var active = 0
    private var peak = 0
    private var openIDs = Set<Int>()
    private var openAll = false
    private var waiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

    var arrivedIDs: [Int] { lock.withLock { arrived } }
    var inFlight: Int { lock.withLock { active } }
    var maxInFlight: Int { lock.withLock { peak } }

    func release(id: Int) {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            openIDs.insert(id)
            return waiters.removeValue(forKey: id) ?? []
        }
        pending.forEach { $0.resume() }
    }

    func releaseAll() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            openAll = true
            let all = waiters.values.flatMap { $0 }
            waiters.removeAll()
            return all
        }
        pending.forEach { $0.resume() }
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        func json(_ obj: Any) -> ArtworkHTTPResponse {
            ArtworkHTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
        }
        let parts = request.url.path.split(separator: "/").map(String.init)
        if parts.count == 4, parts[1] == "tv", parts[3] == "credits", let id = Int(parts[2]) {
            return json(["id": id, "cast": [[String: Any]](), "crew": [[String: Any]]()])
        }
        if parts.count == 3, parts[1] == "tv", let id = Int(parts[2]) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResume: Bool = lock.withLock {
                    arrived.append(id)
                    active += 1
                    peak = max(peak, active)
                    if openAll || openIDs.contains(id) { return true }
                    waiters[id, default: []].append(cont)
                    return false
                }
                if shouldResume { cont.resume() }
            }
            defer { lock.withLock { active -= 1 } }
            return json([
                "id": id, "name": "Show \(id)", "original_name": "Show \(id)", "original_language": "ja",
                "overview": "Overview for show \(id).",
                "first_air_date": "2010-01-01", "genres": [["id": 16, "name": "Animation"]], "poster_path": "/show\(id).jpg",
                "seasons": [
                    ["season_number": 1, "name": "Season 1", "episode_count": 12, "overview": "S1"],
                    ["season_number": 2, "name": "Season 2", "episode_count": 12, "overview": "S2"]
                ],
                "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
            ])
        }
        return ArtworkHTTPResponse(status: 404)
    }
}

private final class PosterSplitTransport: ArtworkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let gateAnchorDetails: Bool
    private let gateImages: Bool
    private var gateOpen = false
    private var imageGateOpen = false
    private var offline = false
    private var unauthorized = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var imageWaiters: [CheckedContinuation<Void, Never>] = []
    private var apiCount = 0
    private var anchorCount = 0
    private var imageCount = 0

    init(gateAnchorDetails: Bool = false, gateImages: Bool = false, offline: Bool = false, unauthorized: Bool = false) {
        self.gateAnchorDetails = gateAnchorDetails
        self.gateImages = gateImages
        self.gateOpen = !gateAnchorDetails
        self.imageGateOpen = !gateImages
        self.offline = offline
        self.unauthorized = unauthorized
    }

    var apiRequestCount: Int { lock.withLock { apiCount } }
    var anchorDetailRequests: Int { lock.withLock { anchorCount } }
    var imageRequestCount: Int { lock.withLock { imageCount } }

    func setOffline(_ value: Bool) { lock.withLock { offline = value } }

    func openAnchorGate() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            gateOpen = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        pending.forEach { $0.resume() }
    }

    func openImageGate() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            imageGateOpen = true
            let list = imageWaiters
            imageWaiters.removeAll()
            return list
        }
        pending.forEach { $0.resume() }
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        if lock.withLock({ offline }) {
            throw URLError(.notConnectedToInternet)
        }
        if request.isImage {
            lock.withLock { imageCount += 1 }
            if gateImages {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let shouldResume: Bool = lock.withLock {
                        if imageGateOpen { return true }
                        imageWaiters.append(cont)
                        return false
                    }
                    if shouldResume { cont.resume() }
                }
            }
            return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 9))
        }
        lock.withLock { apiCount += 1 }
        func json(_ obj: Any) -> ArtworkHTTPResponse {
            ArtworkHTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
        }
        let path = request.url.path
        if path == "/3/configuration" {
            return json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w92", "w500", "original"]]])
        }
        if path == "/3/search/tv" {
            let text = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value ?? ""
            if text == "晴空物语 2" || text == "Sky Tale 2" {
                return json(["page": 1, "results": [
                    OnlineFixtures.tmdbShow(id: 200, name: "晴空物语2", original: "Sky Tale 2", date: "2013-04-02", poster: "/sky2.jpg")
                ]])
            }
            return json(["page": 1, "results": [[String: Any]]()])
        }
        if path == "/3/tv/100" {
            let returnUnauthorized: Bool = lock.withLock {
                anchorCount += 1
                return unauthorized
            }
            if returnUnauthorized {
                return ArtworkHTTPResponse(status: 401)
            }
            if gateAnchorDetails {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let shouldResume: Bool = lock.withLock {
                        if gateOpen { return true }
                        waiters.append(cont)
                        return false
                    }
                    if shouldResume { cont.resume() }
                }
            }
            return json([
                "id": 100, "name": "晴空物语", "original_name": "Sky Tale", "original_language": "ja",
                "first_air_date": "2009-04-05", "genres": [["id": 16, "name": "Animation"]], "poster_path": "/sky.jpg",
                "seasons": [["season_number": 1, "name": "Season 1", "episode_count": 26, "overview": ""]],
                "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
            ])
        }
        if path == "/3/tv/200" {
            return json([
                "id": 200, "name": "晴空物语2", "original_name": "Sky Tale 2", "original_language": "ja",
                "first_air_date": "2013-04-02", "genres": [["id": 16, "name": "Animation"]], "poster_path": "/sky2.jpg",
                "seasons": [["season_number": 1, "name": "Season 1", "episode_count": 13, "overview": ""]],
                "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
            ])
        }
        return ArtworkHTTPResponse(status: 404)
    }
}

private final class SampleCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
