import AppKit
import Foundation
import ImageIO
import Testing
@testable import Flayer

private final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(hours: Double) { lock.lock(); current = current.addingTimeInterval(hours * 3600); lock.unlock() }
    func advance(days: Double) { advance(hours: days * 24) }
}

/// Stands in for an online provider: counts its calls and returns what the test tells it to.
private final class FakeProvider: ArtworkProvider, @unchecked Sendable {
    enum Behaviour { case poster, miss, fail }
    let identifier: String
    private let lock = NSLock()
    private var behaviour: Behaviour
    private var recorded: [ArtworkQuery] = []
    init(_ identifier: String = "tmdb", _ behaviour: Behaviour = .poster) { self.identifier = identifier; self.behaviour = behaviour }
    var queries: [ArtworkQuery] { lock.lock(); defer { lock.unlock() }; return recorded }
    var calls: Int { queries.count }
    private func record(_ query: ArtworkQuery) -> Behaviour {
        lock.lock(); defer { lock.unlock() }
        recorded.append(query)
        return behaviour
    }
    func set(_ value: Behaviour) { lock.lock(); behaviour = value; lock.unlock() }
    func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
        let current = record(query)
        switch current {
        case .poster: return ProviderPoster(data: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 9), provider: identifier, providerID: "603", expiresAt: nil)
        case .miss: return nil
        case .fail: struct Failure: Error {}; throw Failure()
        }
    }
}

/// An online provider that takes its time and records how many calls overlap.
private final class SlowProvider: ArtworkProvider, @unchecked Sendable {
    let identifier = "tmdb"
    private let lock = NSLock()
    private var running = 0
    private(set) var peak = 0
    private(set) var started = 0
    private let delay: Double
    init(delay: Double) { self.delay = delay }
    var startedCount: Int { lock.lock(); defer { lock.unlock() }; return started }
    var peakCount: Int { lock.lock(); defer { lock.unlock() }; return peak }
    private func enter() { lock.lock(); running += 1; started += 1; peak = max(peak, running); lock.unlock() }
    private func leave() { lock.lock(); running -= 1; lock.unlock() }
    func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
        enter()
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        leave()
        return ProviderPoster(data: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 4), provider: identifier, providerID: "7", expiresAt: nil)
    }
}

@MainActor
@Suite("Artwork resolver", .serialized)
struct ArtworkResolverTests {
    private struct Fixture {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: StepClock
        let resolver: ArtworkResolver
        let probe: LocalArtworkProbe
    }

    private func fixture(providers: [any ArtworkProvider] = [], online: Bool = false) throws -> Fixture {
        let root = try ArtworkTestSupport.scratchFolder("resolver")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = StepClock()
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now })
        let probe = LocalArtworkProbe()
        let producer = ArtworkProducer(probe: probe, providers: providers, onlineEnabled: online)
        return Fixture(root: root, library: library, store: store, clock: clock, resolver: ArtworkResolver(store: store, producer: producer, clock: { clock.now }), probe: probe)
    }

    private func finish(_ f: Fixture) {
        f.store.close()
        f.library.close()
        try? FileManager.default.removeItem(at: f.root)
    }

    private func solidJPEG(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, width: Int = 400, height: Int = 600) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: r, green: g, blue: b, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // A little structure so that it is not mistaken for nothing.
        context.setFillColor(red: r * 0.6, green: g * 0.6, blue: b * 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 5))
        return ArtworkTestSupport.encode(context.makeImage()!, type: .jpeg)
    }

    /// Mean colour of the upper half of a stored picture.
    private func meanColour(_ url: URL) throws -> (r: Double, g: Double, b: Double) {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var sum = (0.0, 0.0, 0.0), count = 0.0
        for y in 0..<(image.height / 2) { for x in 0..<image.width { let i = (y * image.width + x) * 4; sum.0 += Double(bytes[i]); sum.1 += Double(bytes[i + 1]); sum.2 += Double(bytes[i + 2]); count += 1 } }
        return (sum.0 / count, sum.1 / count, sum.2 / count)
    }

    private func video(_ url: URL, seconds: Double = 3) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await ArtworkTestSupport.makeVideo(at: url, seconds: seconds)
    }

    // MARK: The five end-to-end cases

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aSideCarPosterIsUsedAndStored() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Films/Dune Wanderer (2014).mp4")
        try await video(file)
        try solidJPEG(0.9, 0.1, 0.1).write(to: f.root.appendingPathComponent("Films/Dune Wanderer (2014)-poster.jpg"))
        let outcome = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(outcome.source == .sidecar && outcome.key == "dunewanderer|2014")
        let url = try #require(outcome.fileURL)
        let colour = try meanColour(url)
        #expect(colour.r > 150 && colour.g < 60 && colour.b < 60)
        let record = try #require(f.store.record(forKey: "dunewanderer|2014"))
        #expect(record.source == .sidecar && record.width <= 600 && record.height <= 900 && record.sourceStamp.hasPrefix("sc|"))
        #expect(outcome.report.networkRequests == 0 && outcome.report.frameNote == nil)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func anEmbeddedCoverIsUsedWhenThereIsNoSideCar() async throws {
        let f = try fixture()
        defer { finish(f) }
        let cover = f.root.appendingPathComponent("cover-source.jpg")
        try solidJPEG(0.1, 0.2, 0.9).write(to: cover)
        let file = f.root.appendingPathComponent("Tiny Hours (2020).mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        let made = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=2",
            "-c:v", "mpeg4", "-attach", cover.path, "-metadata:s:t", "mimetype=image/jpeg", "-metadata:s:t", "filename=cover.jpg", file.path], timeout: 60)
        #expect(made.status == 0)
        let outcome = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(outcome.source == .embedded)
        let colour = try meanColour(try #require(outcome.fileURL))
        #expect(colour.b > 150 && colour.r < 60)
        // The next resolve reuses it without extracting again.
        let again = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(again.reusedExisting && again.source == .embedded)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aFileWithNeitherGetsAGeneratedPosterFromAFrame() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Harbour Lights (2018).mp4")
        try await video(file, seconds: 6)
        let outcome = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(outcome.source == .generated && outcome.record?.width == 600 && outcome.record?.height == 900)
        #expect(outcome.report.framePosition != nil && outcome.report.frameHandling == .sdr)
        #expect(outcome.record?.sourceStamp.hasSuffix("nf") == true)
        #expect(outcome.report.timingsMilliseconds["frames"] != nil && outcome.report.timingsMilliseconds["render"] != nil)
        #expect(FileManager.default.fileExists(atPath: try #require(outcome.fileURL).path))
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func threeEpisodesShareOneKeyAndOneRecord() async throws {
        let f = try fixture()
        defer { finish(f) }
        var items: [ArtworkItem] = []
        for episode in 1...3 {
            let url = f.root.appendingPathComponent("Night Shift/Season 1/Night Shift S01E0\(episode).mp4")
            try await video(url, seconds: 2)
            f.library.noteOpened(source: MediaSource(url: url))
            items.append(ArtworkItem(mediaID: f.library.item(for: url)?.id, url: url))
        }
        var outcomes: [ArtworkOutcome] = []
        for item in items { outcomes.append(await f.resolver.resolve(item)) }
        #expect(Set(outcomes.map(\.key)) == ["nightshift"])
        #expect(f.store.recordCount == 1)
        #expect(outcomes[0].source == .generated && !outcomes[0].reusedExisting)
        #expect(outcomes[1].reusedExisting && outcomes[2].reusedExisting)
        let stats = await f.resolver.statistics
        #expect(stats.stored == 1 && stats.reused == 2)
        // What was identified for each row.
        for (index, item) in items.enumerated() {
            let rowID = try #require(item.mediaID)
            let identity = try #require(f.store.identity(mediaID: rowID))
            #expect(identity.seriesKey == "nightshift" && identity.season == 1 && identity.episode == index + 1)
        }
        // A series poster carries no season or episode: it stands for all of them.
        #expect(outcomes[0].record?.sourceStamp.hasPrefix("g\(GeneratedPosterRenderer.version)|s|") == true)
        // The same by key, from all three files.
        let byKey = await f.resolver.resolve(seriesKey: "nightshift", items: items)
        #expect(byKey.reusedExisting && f.store.recordCount == 1)
    }

    @Test func aRemoteDriveAddressGetsATitleOnlyPoster() async throws {
        let f = try fixture()
        defer { finish(f) }
        let url = URL(string: "smb://nas.local/media/Shows/Night%20Shift/Season%202/Night.Shift.S02E04.1080p.mkv")!
        let outcome = await f.resolver.resolve(ArtworkItem(url: url))
        #expect(outcome.source == .generated && outcome.key == "nightshift")
        #expect(outcome.displayTitle == "Night Shift" && outcome.parsed.season == 2 && outcome.parsed.episode == 4)
        #expect(outcome.report.frameNote == "no local file" && outcome.report.framePosition == nil)
        #expect(outcome.record?.sourceStamp.hasSuffix("nt") == true)
        #expect(outcome.report.networkRequests == 0)
        #expect(f.store.recordCount == 1)
    }

    // MARK: Order and locks

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func theSideCarBeatsTheEmbeddedCoverAndTheUserBeatsBoth() async throws {
        let f = try fixture()
        defer { finish(f) }
        let cover = f.root.appendingPathComponent("c.jpg")
        try solidJPEG(0.1, 0.2, 0.9).write(to: cover)
        let file = f.root.appendingPathComponent("Order Test (2010).mkv")
        let ffmpeg = try #require(ArtworkTestSupport.ffmpeg)
        _ = try await BackendProcess.run(executable: ffmpeg, arguments: ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=2",
            "-c:v", "mpeg4", "-attach", cover.path, "-metadata:s:t", "mimetype=image/jpeg", "-metadata:s:t", "filename=cover.jpg", file.path], timeout: 60)
        try solidJPEG(0.1, 0.9, 0.1).write(to: f.root.appendingPathComponent("poster.jpg"))
        let side = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(side.source == .sidecar)
        // The user chooses a picture: nothing automatic replaces it, not even a forced run.
        let chosen = try ArtworkImageNormalizer.normalize(solidJPEG(0.9, 0.9, 0.1))
        try f.store.setUserImage(chosen, key: side.key)
        let forced = await f.resolver.resolve(ArtworkItem(url: file), force: true)
        #expect(forced.source == .user && forced.reusedExisting)
        let colour = try meanColour(try #require(forced.fileURL))
        #expect(colour.r > 150 && colour.g > 150 && colour.b < 80)
        // Reverting hands the title back to the automatic order.
        try f.store.revertUserChoice(key: side.key)
        #expect(await f.resolver.resolve(ArtworkItem(url: file)).source == .sidecar)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aSideCarAddedLaterReplacesTheGeneratedPoster() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Late Cover (2012).mp4")
        try await video(file, seconds: 2)
        #expect(await f.resolver.resolve(ArtworkItem(url: file)).source == .generated)
        try solidJPEG(0.9, 0.5, 0.1).write(to: f.root.appendingPathComponent("folder.jpg"))
        let later = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(later.source == .sidecar && f.store.recordCount == 1)
        // Taking it away again falls back to a generated poster.
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("folder.jpg"))
        #expect(await f.resolver.resolve(ArtworkItem(url: file)).source == .generated)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func aReplacedFileIsADifferentVersionAndGetsANewPoster() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Versioned (2005).mp4")
        try await video(file, seconds: 2)
        let first = await f.resolver.resolve(ArtworkItem(url: file))
        let again = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(!first.reusedExisting && again.reusedExisting && again.record?.sourceStamp == first.record?.sourceStamp)
        try FileManager.default.removeItem(at: file)
        try await video(file, seconds: 5)
        let replaced = await f.resolver.resolve(ArtworkItem(url: file))
        #expect(!replaced.reusedExisting && replaced.record?.sourceStamp != first.record?.sourceStamp)
        #expect(await f.resolver.statistics.stored == 2 && f.store.recordCount == 1)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func askingAgainRedrawsTheGeneratedPoster() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Again (2016).mp4")
        try await video(file, seconds: 2)
        let first = await f.resolver.resolve(ArtworkItem(url: file))
        f.clock.advance(hours: 1)
        let forced = await f.resolver.resolve(ArtworkItem(url: file), force: true)
        #expect(!forced.reusedExisting && forced.record?.fetchedAt != first.record?.fetchedAt)
        #expect(await f.resolver.statistics.stored == 2 && f.store.recordCount == 1)
    }

    // MARK: Coalescing

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func overlappingRequestsForOneTitleShareOneRun() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Crowd (2019).mp4")
        try await video(file, seconds: 4)
        let resolver = f.resolver
        let outcomes = await withTaskGroup(of: ArtworkOutcome.self) { group -> [ArtworkOutcome] in
            for _ in 0..<8 { group.addTask { await resolver.resolve(ArtworkItem(url: file)) } }
            var all: [ArtworkOutcome] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        let stats = await resolver.statistics
        #expect(outcomes.count == 8 && Set(outcomes.map(\.key)) == ["crowd|2019"])
        #expect(stats.stored == 1 && f.store.recordCount == 1)
        #expect(stats.runs + stats.coalesced == 8 && stats.coalesced >= 1)
        #expect(outcomes.allSatisfy { $0.fileURL != nil })
    }

    // MARK: Online: off by default

    @Test func withNoProviderAndTheDefaultSettingsNothingCanMakeARequest() async throws {
        let f = try fixture()
        defer { finish(f) }
        let outcome = await f.resolver.resolve(ArtworkItem(url: URL(string: "smb://nas/Films/Quiet.Film.2020.mkv")!))
        #expect(outcome.source == .generated && outcome.report.onlineState == "none")
        await f.resolver.setOnlineEnabled(true)   // enabled, but nothing is installed: still nothing to call
        let forced = await f.resolver.resolve(ArtworkItem(url: URL(string: "smb://nas/Films/Quiet.Film.2020.mkv")!), force: true)
        #expect(forced.source == .generated && forced.report.networkRequests == 0 && forced.report.onlineState == "none")
        #expect(await f.resolver.statistics.networkRequests == 0)
    }

    @Test func aProviderIsNeverCalledWhileOnlineMatchingIsOff() async throws {
        let provider = FakeProvider()
        let f = try fixture(providers: [provider], online: false)
        defer { finish(f) }
        let url = URL(string: "smb://nas/Films/Quiet.Film.2020.mkv")!
        let outcome = await f.resolver.resolve(ArtworkItem(url: url))
        _ = await f.resolver.resolve(ArtworkItem(url: url), force: true)
        #expect(outcome.source == .generated && provider.calls == 0)
        #expect(outcome.record?.sourceStamp.contains("|n") == true)
    }

    @Test func anInstalledProviderIsUsedWhenOnlineMatchingIsOnAndSendsOnlyTheTitleYearAndKind() async throws {
        let provider = FakeProvider("tmdb")
        let f = try fixture(providers: [provider], online: true)
        defer { finish(f) }
        let url = URL(string: "smb://nas/private-share/Quiet.Film.2020.1080p.BluRay.x264-GRP.mkv")!
        let outcome = await f.resolver.resolve(ArtworkItem(url: url))
        #expect(outcome.source == .online && outcome.record?.provider == "tmdb" && outcome.record?.providerID == "603")
        #expect(outcome.report.onlineState == "hit")
        #expect(provider.queries == [ArtworkQuery(title: "Quiet Film", year: 2020, kind: .film, providerIDs: [:])])
        // The next resolve finds the stored poster and asks nobody.
        let again = await f.resolver.resolve(ArtworkItem(url: url))
        #expect(again.reusedExisting && again.source == .online && provider.calls == 1)
    }

    @Test func aMissIsNotAskedAgainForThirtyDaysAndAnErrorIsRetriedAfterAnHour() async throws {
        let provider = FakeProvider("tmdb", .miss)
        let f = try fixture(providers: [provider], online: true)
        defer { finish(f) }
        let url = URL(string: "smb://nas/Films/Obscure.Short.2001.mkv")!
        let first = await f.resolver.resolve(ArtworkItem(url: url))
        #expect(first.source == .generated && first.report.onlineState == "miss" && provider.calls > 0)
        let afterFirst = provider.calls
        f.clock.advance(days: 29)
        let early = await f.resolver.resolve(ArtworkItem(url: url))
        #expect(early.reusedExisting && provider.calls == afterFirst)
        f.clock.advance(days: 2)
        provider.set(.poster)
        let late = await f.resolver.resolve(ArtworkItem(url: url))
        #expect(late.source == .online && provider.calls > afterFirst)

        // Errors are not remembered as misses.
        let failing = FakeProvider("tmdb", .fail)
        let g = try fixture(providers: [failing], online: true)
        defer { finish(g) }
        let other = URL(string: "smb://nas/Films/Flaky.Network.2002.mkv")!
        let failed = await g.resolver.resolve(ArtworkItem(url: other))
        #expect(failed.source == .generated && failed.report.onlineState == "error")
        let calls = failing.calls
        g.clock.advance(hours: 0.5)
        #expect(await g.resolver.resolve(ArtworkItem(url: other)).reusedExisting && failing.calls == calls)
        g.clock.advance(hours: 1)
        failing.set(.poster)
        #expect(await g.resolver.resolve(ArtworkItem(url: other)).source == .online)
    }

    @Test func providersAreAskedInTheOrderOfTheKind() {
        #expect(ArtworkProviderChain.order(for: .anime) == ["bangumi", "tmdb"])
        #expect(ArtworkProviderChain.order(for: .series) == ["tmdb", "tvmaze", "bangumi"])
        #expect(ArtworkProviderChain.order(for: .film) == ["tmdb", "bangumi"])
    }

    // MARK: Odd input

    @Test func aNameWithNoLettersStillGetsAKeyThatDoesNotContainThePath() async throws {
        let f = try fixture()
        defer { finish(f) }
        let outcome = await f.resolver.resolve(ArtworkItem(url: URL(string: "smb://nas/private-share/!!!.mkv")!))
        #expect(outcome.key.hasPrefix("untitled-") && !outcome.key.contains("private"))
        #expect(outcome.source == .generated)
    }

    @Test func noItemsGivesAnEmptyOutcomeNotACrash() async throws {
        let f = try fixture()
        defer { finish(f) }
        let outcome = await f.resolver.resolve(seriesKey: "nothing", items: [])
        #expect(outcome.record == nil && outcome.source == .miss)
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg)) func theResolverWorksOffTheMainActor() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Off Main (2021).mp4")
        try await video(file, seconds: 2)
        // A main-actor ticker keeps counting while the resolver works; if the resolver blocked the main actor the
        // count would stay at zero until it finished.
        var ticks = 0
        let resolver = f.resolver
        let work = Task.detached { await resolver.resolve(ArtworkItem(url: file)) }
        while !work.isCancelled {
            if await Task.detached(operation: { false }).value { break }
            ticks += 1
            try await Task.sleep(nanoseconds: 5_000_000)
            if ticks > 1000 || f.store.recordCount > 0 { break }
        }
        let outcome = await work.value
        #expect(outcome.source == .generated && ticks > 2, "main actor ticked \(ticks) times while the poster was made")
    }

    // MARK: Fixes after the independent check

    @Test func namesThatSayNothingAboutAFilmAreNeverSentToAProvider() async throws {
        let provider = FakeProvider("tmdb")
        let f = try fixture(providers: [provider], online: true)
        defer { finish(f) }
        for name in ["IMG_4821.MOV", "DSC_0033.mp4", "WeChat_20240305101500.mp4", "VID_20240315_142233.mp4", "a1b2c3d4e5f6a7b8.mp4",
                     "Screen Recording 2024-03-05 at 10.15.00.mov", "video.mp4", "2.mp4"] {
            let url = URL(string: "smb://nas/Clips/\(name)")!
            let outcome = await f.resolver.resolve(ArtworkItem(url: url))
            let again = await f.resolver.resolve(ArtworkItem(url: url), force: true)
            #expect(outcome.source == .generated && again.source == .generated, "\(name)")
            #expect(outcome.report.onlineState == "none" && again.report.networkRequests == 0, "\(name)")
        }
        #expect(provider.calls == 0, "queries: \(provider.queries)")
        // The same folder, a real name: asked once.
        let real = await f.resolver.resolve(ArtworkItem(url: URL(string: "smb://nas/Clips/Quiet.Film.2020.1080p.mkv")!))
        #expect(real.source == .online && provider.calls == 1)
    }

    @Test func aTitleThatIsOnlyTheRawFileNameIsNotEligible() async throws {
        let item = ArtworkItem(url: URL(string: "smb://nas/Clips/IMG_4821.MOV")!)
        let title = try #require(await ArtworkIdentifier.prepare(items: [item]))
        #expect(!title.isOnlineEligible)
        let named = try #require(await ArtworkIdentifier.prepare(items: [ArtworkItem(url: URL(string: "smb://nas/Films/Quiet.Film.2020.mkv")!)]))
        #expect(named.isOnlineEligible)
        let series = try #require(await ArtworkIdentifier.prepare(items: [ArtworkItem(url: URL(string: "smb://nas/Shows/Night.Shift.S01E02.mkv")!)]))
        #expect(series.isOnlineEligible)
    }

    @Test func stampsCountersAndNumberOnlyNamesAreNotEligible() async throws {
        for name in ["20240101_123456.mp4", "1700000000.mp4", "12345678.mp4", "00012.mp4", "P1000123.mp4", "视频_20240101.mp4",
                     "20240101.mp4", "2024-01-01 12.34.56.mp4", "DSC00123.mp4", "VID 0001.mp4"] {
            let item = ArtworkItem(url: URL(string: "smb://nas/Clips/\(name)")!)
            let title = try #require(await ArtworkIdentifier.prepare(items: [item]))
            #expect(!title.isOnlineEligible, "\(name) -> \(title.displayTitle)")
        }
        // Short numbers and mixed names are real titles.
        for title in ["1917", "300", "2012", "Apollo 13", "Se7en", "12 Angry Men", "第9区"] {
            #expect(PreparedTitle.looksLikeATitle(title), "\(title)")
        }
        for title in ["20240101 123456", "00012", "P1000123", "1700000000", "7"] {
            #expect(!PreparedTitle.looksLikeATitle(title), "\(title)")
        }
    }

    @Test func atMostTheConfiguredNumberOfPipelinesRunAtOnce() async throws {
        let provider = SlowProvider(delay: 0.15)
        let f = try fixture()
        defer { finish(f) }
        let producer = ArtworkProducer(probe: f.probe, providers: [provider], onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: f.store, producer: producer, maximumConcurrentRuns: 2, clock: { f.clock.now })
        let outcomes = await withTaskGroup(of: ArtworkOutcome.self) { group in
            for index in 0..<10 { group.addTask { await resolver.resolve(ArtworkItem(url: URL(string: "smb://nas/Films/Quiet.Film.\(2000 + index).mkv")!)) } }
            var all: [ArtworkOutcome] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        #expect(outcomes.count == 10 && outcomes.allSatisfy { $0.source == .online })
        #expect(provider.startedCount == 10)
        #expect(provider.peakCount <= 2, "peak \(provider.peakCount)")
        #expect(provider.peakCount >= 1)
        #expect(await resolver.statistics.runs == 10)
    }

    @Test func withHistoryRecordingOffNothingIsIdentifiedStoredOrFetched() async throws {
        let provider = FakeProvider("tmdb")
        let f = try fixture(providers: [provider], online: true)
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Quiet.Film.2020.mkv")
        try Data([1, 2, 3]).write(to: file)
        f.library.noteOpened(source: MediaSource(url: file))
        let id = try #require(f.library.item(for: file)).id
        await f.resolver.setRecordsHistory(false)
        let off = await f.resolver.resolve(ArtworkItem(mediaID: id, url: file))
        #expect(off.source == .miss && off.record == nil)
        #expect(provider.calls == 0 && f.store.identityCount == 0 && f.store.recordCount == 0)
        await f.resolver.setRecordsHistory(true)
        let on = await f.resolver.resolve(ArtworkItem(mediaID: id, url: file))
        #expect(on.source == .online && provider.calls == 1 && f.store.identityCount == 1 && f.store.recordCount == 1)
        // Off again: the stored poster is still shown, nothing new is asked.
        await f.resolver.setRecordsHistory(false)
        let shown = await f.resolver.resolve(ArtworkItem(mediaID: id, url: file), force: true)
        #expect(shown.source == .online && shown.reusedExisting && provider.calls == 1)
    }

    @Test func theIdentificationRowCarriesTheFileSizeFromTheOffActorStat() async throws {
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Quiet.Film.2020.mkv")
        try Data([1, 2, 3, 4, 5]).write(to: file)
        f.library.noteOpened(source: MediaSource(url: file))
        let id = try #require(f.library.item(for: file)).id
        _ = await f.resolver.resolve(ArtworkItem(mediaID: id, url: file))
        let identity = try #require(f.store.identity(mediaID: id))
        #expect(identity.fileSize == 5 && identity.fileModified != nil)
    }

    @Test func aResolveRunningDuringClearHistoryStoresNothingAfterIt() async throws {
        let provider = SlowProvider(delay: 0.5)
        let f = try fixture()
        defer { finish(f) }
        let file = f.root.appendingPathComponent("Quiet.Film.2020.mkv")
        try Data([1, 2, 3]).write(to: file)
        f.library.noteOpened(source: MediaSource(url: file))
        let id = try #require(f.library.item(for: file)).id
        let producer = ArtworkProducer(probe: f.probe, providers: [provider], onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: f.store, producer: producer, clock: { f.clock.now })
        let running = Task { await resolver.resolve(ArtworkItem(mediaID: id, url: file)) }
        var waited = 0
        while provider.startedCount == 0, waited < 200 { try await Task.sleep(nanoseconds: 20_000_000); waited += 1 }
        #expect(provider.startedCount == 1, "the resolve reached the provider")
        f.library.clearHistory()
        let outcome = await running.value
        #expect(outcome.record == nil && outcome.fileURL == nil)
        #expect(f.store.recordCount == 0 && f.store.identityCount == 0)
        // A resolve after the clear works again.
        let after = await resolver.resolve(ArtworkItem(mediaID: id, url: file))
        #expect(after.record != nil && f.store.recordCount == 1)
    }
}
