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
                     frameSampler: (@Sendable (URL, EmbeddedCoverTools) async -> PosterFrameOutcome)? = nil) throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("posterstore")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let artwork = try #require(library.artworkStore)
        var producer = ArtworkProducer(providers: providers, onlineEnabled: online, sampleFrames: frameSampler != nil)
        if let frameSampler { producer.localFrameSampler = frameSampler; producer.embeddedCover = { _, _ in nil } }
        let resolver = ArtworkResolver(store: artwork, producer: producer)
        let store = FlayerPosterStore(artworkStore: artwork, resolver: resolver, byteLimit: byteLimit, maximumConcurrentPipelines: concurrent, isPassive: passive)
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
}

private final class SampleCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
