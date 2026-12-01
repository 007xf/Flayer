import Foundation
import Testing
@testable import Flayer

@Suite struct ArtworkFramePipelineTests {
    private actor Sampler {
        var calls = 0
        var frame: RGBFrame?

        func supply(_ frame: RGBFrame) { self.frame = frame }
        func clear() { frame = nil }

        func sample() -> PosterFrameOutcome {
            calls += 1
            guard let frame else { return .none(reason: "every frame was black, white or flat", candidates: []) }
            return .chosen(PosterFrameChoice(frame: frame, position: 2, score: PosterFrameScorer.score(frame),
                                            handling: .sdr, candidates: []))
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
    }

    private struct NoDrives: RemoteDriveResolving {
        func owns(_ url: URL) -> Bool { false }
        func driveID(of url: URL) -> String? { nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    }

    private struct Provider: ArtworkProvider {
        let identifier = "tmdb"
        let bytes: Data

        func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
            ProviderPoster(data: bytes, provider: identifier, providerID: "fixture", expiresAt: nil)
        }
    }

    private struct Fixture {
        let root: URL
        let file: URL
        let database: URL
        let store: ArtworkStore
        let clock: Clock

        init() throws {
            root = try ArtworkTestSupport.scratchFolder("artwork-frame-pipeline")
            file = root.appendingPathComponent("Example Feature (2002).mp4")
            try Data([1]).write(to: file)
            database = root.appendingPathComponent("library.sqlite")
            let connection = try SQLiteDatabase(path: database.path)
            try connection.execute("CREATE TABLE media (id INTEGER PRIMARY KEY)")
            try connection.execute(ArtworkSchema.statements)
            connection.close()
            let clock = Clock()
            self.clock = clock
            store = try ArtworkStore(databaseURL: database, directories: .beside(databaseURL: database), clock: { clock.now })
        }

        func finish() {
            store.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func picture(level: UInt8? = nil) -> RGBFrame {
        let pixels = (0..<(96 * 54)).flatMap { index -> [UInt8] in
            if let level { return [level, level, level] }
            return index % 96 < 48 ? [45, 100, 180] : [210, 155, 55]
        }
        return RGBFrame(width: 96, height: 54, pixels: pixels)!
    }

    @Test(arguments: [false, true])
    func sourceOrderWithAndWithoutAFrame(hasFrame: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let sampler = Sampler()
        if hasFrame { await sampler.supply(Self.picture()) }
        let bytes = ArtworkTestSupport.jpeg()
        let picture = try ArtworkImageNormalizer.normalize(bytes)
        var producer = ArtworkProducer(providers: [Provider(bytes: bytes)], onlineEnabled: true)
        producer.localFrameSampler = { _, _ in await sampler.sample() }
        producer.embeddedCover = { _, _ in picture }
        let resolver = ArtworkResolver(store: fixture.store, producer: producer, drives: NoDrives(), clock: { fixture.clock.now })
        let item = ArtworkItem(url: fixture.file)
        let title = try #require(await ArtworkIdentifier.prepare(items: [item]))
        let sidecar = fixture.file.deletingPathExtension().appendingPathExtension("jpg")
        try bytes.write(to: sidecar)
        try fixture.store.setUserImage(picture, key: title.key)
        #expect(await resolver.resolve(item).source == .user)
        try await resolver.restoreAutomatic(forKey: title.key)
        #expect(await resolver.resolve(item).source == .sidecar)
        try FileManager.default.removeItem(at: sidecar)
        #expect(await resolver.resolve(item, force: true).source == .embedded)

        producer.embeddedCover = { _, _ in nil }
        let withoutEmbedded = ArtworkResolver(store: fixture.store, producer: producer, drives: NoDrives(), clock: { fixture.clock.now })
        #expect(await withoutEmbedded.resolve(item, force: true).source == .online)
        #expect(await sampler.calls == 0)

        let generated = await withoutEmbedded.resolve(item, force: true, onlineAllowed: false)
        #expect(generated.source == .generated)
        #expect(generated.record?.sourceStamp.last == (hasFrame ? "f" : "t"))
        #expect(await sampler.calls == 1)
    }

    @Test func failedSampleRetriesAtTheDeadlineAndOnPlaybackDemand() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let sampler = Sampler()
        var producer = ArtworkProducer()
        producer.localFrameSampler = { _, _ in await sampler.sample() }
        producer.embeddedCover = { _, _ in nil }
        let resolver = ArtworkResolver(store: fixture.store, producer: producer, drives: NoDrives(), clock: { fixture.clock.now })
        let item = ArtworkItem(url: fixture.file)
        let first = await resolver.resolve(item)
        let stamp = try #require(first.record?.sourceStamp)
        #expect(ArtworkFrameAttempt(stamp: stamp) == ArtworkFrameAttempt(reason: .rejected, at: fixture.clock.now))
        fixture.clock.advance(ArtworkExpiry.day - 1)
        #expect(await resolver.resolve(item).reusedExisting)
        #expect(await sampler.calls == 1)
        #expect(await resolver.frameRetryDue(forKey: first.key) == false)
        fixture.clock.advance(1)
        #expect(await resolver.frameRetryDue(forKey: first.key))
        let retried = await resolver.resolve(item)
        #expect(retried.fileURL == first.fileURL)
        #expect(ArtworkFrameAttempt(stamp: try #require(retried.record?.sourceStamp))?.at == fixture.clock.now)
        #expect(await sampler.calls == 2)
        await sampler.supply(Self.picture())
        let played = await resolver.resolve(seriesKey: first.key, items: [item], retryFrames: true)
        #expect(played.record?.sourceStamp.last == "f")
        #expect(played.fileURL != first.fileURL)
        #expect(await sampler.calls == 3)
    }

    @Test func playbackFrameReplacesALegacyAbstractPosterAndSurvivesResolverRecreation() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let item = ArtworkItem(url: URL(string: "https://www.youtube.com/watch?v=abcdefghijk")!)
        let producer = ArtworkProducer()
        let resolver = ArtworkResolver(store: fixture.store, producer: producer, drives: NoDrives())
        let initial = await resolver.resolve(item)
        let record = try #require(initial.record)
        let legacyStamp = record.sourceStamp.split(separator: "|").prefix(3).joined(separator: "|") + "|nt"
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(seed: 8))
        let old = try fixture.store.store(artwork, key: record.titleKey, source: .generated, sourceStamp: legacyStamp)
        let generation = fixture.store.currentGeneration
        #expect(await resolver.offerPlaybackFrame(Self.picture(), for: item.url, generation: generation))

        let reopened = ArtworkResolver(store: fixture.store, producer: producer, drives: NoDrives())
        #expect(await reopened.frameRetryDue(forKey: initial.key, items: [item]))
        let updated = await reopened.resolve(item)
        #expect(updated.report.frameNote == "playback frame")
        #expect(updated.record?.sourceStamp.last == "f")
        #expect(updated.fileURL != fixture.store.fileURL(for: old))
        #expect(await reopened.resolve(item).reusedExisting)
    }

    @Test func intakeRejectsBlackAndFlatFramesAndHonorsHistoryEpochs() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let resolver = ArtworkResolver(store: fixture.store, producer: ArtworkProducer(sampleFrames: false), drives: NoDrives())
        let url = fixture.file
        let generation = fixture.store.currentGeneration
        let token = try #require(fixture.store.frameWorkToken)
        #expect(await resolver.offerPlaybackFrame(Self.picture(level: 0), for: url, generation: generation) == false)
        #expect(await resolver.offerPlaybackFrame(Self.picture(level: 128), for: url, generation: generation) == false)
        #expect(!fixture.store.hasPlaybackFrame(for: url))

        fixture.store.setFrameWorkEnabled(false)
        #expect(await resolver.offerPlaybackFrame(Self.picture(), for: url, generation: generation) == false)
        fixture.store.setFrameWorkEnabled(true)
        #expect(await resolver.offerPlaybackFrame(Self.picture(), for: url, generation: generation, frameToken: token) == false)
        #expect(await resolver.offerPlaybackFrame(Self.picture(), for: url, generation: generation))
        #expect(fixture.store.hasPlaybackFrame(for: url))
        _ = await resolver.resolve(ArtworkItem(url: url))
        try fixture.store.clearAutomatic()
        #expect(!fixture.store.hasPlaybackFrame(for: url))
        #expect(fixture.store.recordCount == 0)
        #expect(await resolver.offerPlaybackFrame(Self.picture(), for: url, generation: generation) == false)
    }

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    @Test func aRemoteSampleIsSkippedWhileTheSameItemPlaysAndRunsAfterwards() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let url = try #require(URL(string: "https://drive.example.invalid/media/Example.mp4"))
        let other = try #require(URL(string: "https://drive.example.invalid/media/Other.mp4"))
        let generation = fixture.store.currentGeneration
        let token = try #require(fixture.store.frameWorkToken)
        let calls = Counter()
        let chosen = PosterFrameOutcome.chosen(PosterFrameChoice(frame: Self.picture(), position: 3,
                                                                  score: PosterFrameScorer.score(Self.picture()), handling: .sdr, candidates: []))
        fixture.store.setArtworkPlaybackSource(url)
        let whilePlaying = await fixture.store.sampleRemote(url, generation: generation, frameToken: token) {
            await calls.increment(); return chosen
        }
        guard case .none(let reason, _) = whilePlaying else { Issue.record("a playing item must not be sampled"); return }
        #expect(reason == "remote sampling deferred during playback")
        #expect(ArtworkFrameAttempt.reason(for: reason) == .playing)
        #expect(await calls.value == 0)
        let otherOutcome = await fixture.store.sampleRemote(other, generation: generation, frameToken: token) {
            await calls.increment(); return chosen
        }
        guard case .chosen = otherOutcome else { Issue.record("another item is not blocked by the playing one"); return }
        fixture.store.setArtworkPlaybackSource(nil)
        let afterwards = await fixture.store.sampleRemote(url, generation: generation, frameToken: token) {
            await calls.increment(); return chosen
        }
        guard case .chosen = afterwards else { Issue.record("sampling resumes once playback has stopped"); return }
        #expect(await calls.value == 2)
    }

    @Test func aFailedResampleKeepsAnExistingFramePosterEvenWhenForced() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let sampler = Sampler()
        await sampler.supply(Self.picture())
        var producer = ArtworkProducer()
        producer.localFrameSampler = { _, _ in await sampler.sample() }
        producer.embeddedCover = { _, _ in nil }
        let resolver = ArtworkResolver(store: fixture.store, producer: producer, drives: NoDrives(), clock: { fixture.clock.now })
        let item = ArtworkItem(url: fixture.file)
        let first = await resolver.resolve(item)
        #expect(first.record?.sourceStamp.last == "f")
        await sampler.clear()
        let forced = await resolver.resolve(item, force: true)
        #expect(await sampler.calls == 2)
        #expect(forced.source == .generated)
        #expect(forced.record?.sourceStamp.last == "f")
        #expect(forced.fileURL == first.fileURL)
    }

    @Test(arguments: [true, false])
    func aRemoteFrameInTheProducerChainSetsTheStampAndTheRetryPolicy(chosen: Bool) async throws {
        let item = ArtworkItem(url: try #require(URL(string: "https://drive.example.invalid/media/Example%20Feature%20(2002).mp4")))
        let title = try #require(await ArtworkIdentifier.prepare(items: [item]))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let picture = Self.picture()
        let outcome: PosterFrameOutcome = chosen
            ? .chosen(PosterFrameChoice(frame: picture, position: 5, score: PosterFrameScorer.score(picture), handling: .sdr, candidates: []))
            : .none(reason: "remote sampling deferred during playback", candidates: [])
        let result = await ArtworkProducer().produce(title, existing: nil, force: false, skipOnline: true, now: now,
                                                     allowFrameSampling: true, retryFrames: false,
                                                     remoteFrame: { _ in outcome }, playbackFrame: { nil })
        let stamp = try #require(result.production?.stamp)
        if chosen {
            #expect(stamp.last == "f")
            #expect(result.report.frameNote?.hasPrefix("frame at") == true)
        } else {
            #expect(stamp.last == "t")
            let attempt = try #require(ArtworkFrameAttempt(stamp: stamp))
            #expect(attempt.reason == .playing)
            #expect(attempt.retryAt == now.addingTimeInterval(60))
        }
    }

    private struct OneDrive: RemoteDriveResolving {
        func owns(_ url: URL) -> Bool { url.host == "drive.example.invalid" }
        func driveID(of url: URL) -> String? { owns(url) ? "drive-a" : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    }

    @Test(arguments: [false, true])
    func thePosterWallReadsFramesFromADriveOnlyWhileItsSwitchIsOn(switchOn: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let sampler = Sampler()
        let resolver = ArtworkResolver(store: fixture.store, producer: ArtworkProducer(), drives: OneDrive(),
                                       remoteFrameSampler: { _, _, _ in await sampler.sample() }, clock: { fixture.clock.now })
        await resolver.setDriveFrameReading(["drive-a": switchOn])
        let item = ArtworkItem(url: try #require(URL(string: "https://drive.example.invalid/media/Example%20Feature%20(2002).mp4")))
        let outcome = await resolver.resolve(item, onlineAllowed: false)
        #expect(await sampler.calls == (switchOn ? 1 : 0))
        #expect(outcome.source == .generated)
    }

    @Test func aSwitchOfAnotherDriveDoesNotStopFrameReading() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let sampler = Sampler()
        let resolver = ArtworkResolver(store: fixture.store, producer: ArtworkProducer(), drives: OneDrive(),
                                       remoteFrameSampler: { _, _, _ in await sampler.sample() }, clock: { fixture.clock.now })
        await resolver.setDriveFrameReading(["drive-b": false])
        let item = ArtworkItem(url: try #require(URL(string: "https://drive.example.invalid/media/Example%20Feature%20(2002).mp4")))
        _ = await resolver.resolve(item, onlineAllowed: false)
        #expect(await sampler.calls == 1)
    }

    @Test func networkFailuresRetryAfterTenMinutesNotTomorrow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for note in ["network unavailable or metered", "drive sample timed out", PosterFrameSampler.localStatTimedOutReason] {
            let attempt = ArtworkFrameAttempt(reason: ArtworkFrameAttempt.reason(for: note), at: now)
            #expect(attempt.reason == .network)
            #expect(attempt.retryAt == now.addingTimeInterval(600))
        }
        #expect(ArtworkFrameAttempt(reason: .unreadable, at: now).retryAt == now.addingTimeInterval(ArtworkExpiry.day))
    }

    @Test func clearingTheCacheRemovesPlaybackFramesAndCancelsRunningRemoteSamples() async throws {
        let fixture = try Fixture()
        defer { fixture.finish() }
        let url = try #require(URL(string: "https://drive.example.invalid/media/Example.mp4"))
        let generation = fixture.store.currentGeneration
        let token = try #require(fixture.store.frameWorkToken)
        #expect(fixture.store.savePlaybackFrame(Self.picture(), for: url, generation: generation, frameToken: token))
        #expect(fixture.store.hasPlaybackFrame(for: url))
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let store = fixture.store
        let running = Task {
            await store.sampleRemote(url, generation: generation, frameToken: token) {
                signal.yield(())
                while !Task.isCancelled { await Task.yield() }
                return .none(reason: "drive sample cancelled", candidates: [])
            }
        }
        for await _ in started { break }
        fixture.store.clearCache()
        let outcome = await running.value
        guard case .none(let reason, _) = outcome else { Issue.record("a cancelled sample is not a frame"); return }
        #expect(reason == "remote sampling deferred during playback")
        #expect(!fixture.store.hasPlaybackFrame(for: url))
    }
}
