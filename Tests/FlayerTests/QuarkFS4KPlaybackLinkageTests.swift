import Foundation
import Testing
@testable import Flayer

@Suite("QuarkFS 4K playback linkage", .serialized, .timeLimit(.minutes(1)))
struct QuarkFS4KPlaybackLinkageTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func waitForWaiters(_ count: Int, on host: String, scheduler: RemoteCacheHostScheduler) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while scheduler.waiterCount(for: host) != count {
            try Task.checkCancellation()
            guard ContinuousClock.now < limit else { throw URLError(.timedOut) }
            await Task.yield()
        }
    }

    @Test func exclusivePlayersPreemptOnceAndParkUntilTheLastOneLeaves() async throws {
        let scheduler = RemoteCacheHostScheduler(), calls = Counter()
        let host = "fixture-origin", first = UUID(), second = UUID()
        let a = try await scheduler.acquire(host: host, priority: .background, onPreempt: { calls.increment() })
        let b = try await scheduler.acquire(host: host, priority: .background, onPreempt: { calls.increment() })
        let c = try await scheduler.acquire(host: host, priority: .background)
        scheduler.register(first, host: host, exclusive: true)
        scheduler.register(second, host: host, exclusive: true)
        #expect(calls.value == 2)
        #expect(scheduler.inFlightCount(for: host) == 3) // Cancellation is cooperative, not a fictitious free lane.
        c.updatePreemption(.background, onPreempt: { calls.increment() })
        #expect(calls.value == 3) // A late-installed cancellation handler also runs.
        a.release(); b.release(); c.release()

        let queued = Task { try await scheduler.acquire(host: host, priority: .background) }
        let cancelled = Task { try await scheduler.acquire(host: host, priority: .background) }
        defer { queued.cancel(); cancelled.cancel(); scheduler.unregister(first); scheduler.unregister(second) }
        try await waitForWaiters(2, on: host, scheduler: scheduler)
        #expect(scheduler.inFlightCount(for: host) == 0)
        let other = try await scheduler.acquire(host: "other-fixture", priority: .background)
        other.release()
        cancelled.cancel()
        do { _ = try await cancelled.value; Issue.record("Cancelled waiter received a permit") }
        catch is CancellationError {}
        scheduler.unregister(first)
        #expect(scheduler.waiterCount(for: host) == 1)
        scheduler.unregister(second)
        let resumed = try await queued.value
        let x = try await scheduler.acquire(host: host, priority: .background)
        let y = try await scheduler.acquire(host: host, priority: .background)
        #expect(scheduler.inFlightCount(for: host) == RemoteCacheHostScheduler.connectionLimit)
        resumed.release(); x.release(); y.release()
    }

    @Test func redirectedOriginInheritsExclusivityAndGenericPlayerKeepsOneLane() async throws {
        let scheduler = RemoteCacheHostScheduler(), generic = UUID(), exclusive = UUID()
        let host = "delivery-fixture", calls = Counter()
        scheduler.register(generic, host: host)
        let active = try await scheduler.acquire(host: host, priority: .background, onPreempt: { calls.increment() })
        let waiting = Task { try await scheduler.acquire(host: host, priority: .background) }
        defer { waiting.cancel(); scheduler.unregister(exclusive); scheduler.unregister(generic) }
        try await waitForWaiters(1, on: host, scheduler: scheduler)
        #expect(calls.value == 0)
        scheduler.register(exclusive, host: "original-fixture", exclusive: true)
        let delivery = try await scheduler.acquire(host: host, priority: .player, playerReader: exclusive)
        delivery.release()
        #expect(calls.value == 1)
        active.release()
        #expect(scheduler.waiterCount(for: host) == 1)
        scheduler.unregister(exclusive)
        let restored = try await waiting.value
        #expect(scheduler.hasActivePlayer(for: host))
        restored.release()
    }

    @Test func onlyCurrentOriginAndSchedulerShareOneSidecarSlotBelowPlayer() async throws {
        let scheduler = RemoteCacheHostScheduler(), unrelatedScheduler = RemoteCacheHostScheduler()
        let reader = UUID(), firstByte = UUID(), host = "control-fixture", other = "other-fixture"
        scheduler.register(reader, host: host, exclusive: true)
        scheduler.register(reader, host: other, exclusive: true)
        unrelatedScheduler.register(reader, host: host, exclusive: true)
        let scope = RemoteCacheHostScheduler.SidecarScope(scheduler: scheduler, origin: host)

        let background = Task { try await scheduler.acquire(host: host, priority: .background) }
        let wrongOrigin = Task { try await scheduler.acquireSidecar(host: other, scope: scope) }
        let wrongScheduler = Task { try await unrelatedScheduler.acquireSidecar(host: host, scope: scope) }
        defer {
            background.cancel(); wrongOrigin.cancel(); wrongScheduler.cancel()
            scheduler.unregister(reader); unrelatedScheduler.unregister(reader)
        }
        try await waitForWaiters(1, on: host, scheduler: scheduler)
        try await waitForWaiters(1, on: other, scheduler: scheduler)
        try await waitForWaiters(1, on: host, scheduler: unrelatedScheduler)

        scheduler.beginPlayerFirstByteWait(firstByte, host: host)
        defer { scheduler.endPlayerFirstByteWait(firstByte) }
        let firstSidecar = Task { try await scheduler.acquireSidecar(host: host, scope: scope) }
        defer { firstSidecar.cancel() }
        try await waitForWaiters(2, on: host, scheduler: scheduler)
        let player = try await scheduler.acquire(host: host, priority: .player)
        scheduler.endPlayerFirstByteWait(firstByte)
        let sidecar = try await firstSidecar.value
        let nextSidecar = Task { try await scheduler.acquireSidecar(host: host, scope: scope) }
        defer { nextSidecar.cancel() }
        // Second sidecar parks despite a free lane; a second real player can still use that lane.
        try await waitForWaiters(2, on: host, scheduler: scheduler)
        let secondPlayer = try await scheduler.acquire(host: host, priority: .player)
        #expect(scheduler.inFlightCount(for: host) == RemoteCacheHostScheduler.connectionLimit)
        sidecar.release()
        let next = try await nextSidecar.value
        #expect(scheduler.waiterCount(for: host) == 1)
        #expect(scheduler.waiterCount(for: other) == 1)
        #expect(unrelatedScheduler.waiterCount(for: host) == 1)
        next.release(); player.release(); secondPlayer.release()

        scheduler.unregister(reader)
        unrelatedScheduler.unregister(reader)
        try await background.value.release()
        try await wrongOrigin.value.release()
        try await wrongScheduler.value.release()
    }

    @Test func transcriptionSharesSidecarSlotAndLosesItWhenItsPlayerRetires() async throws {
        let scheduler = RemoteCacheHostScheduler(), calls = Counter()
        let host = "auxiliary-fixture", parent = UUID(), next = UUID()
        scheduler.register(parent, host: host, exclusive: true)
        scheduler.register(next, host: host, exclusive: true)
        defer { scheduler.unregister(parent); scheduler.unregister(next) }
        let scope = RemoteCacheHostScheduler.TranscriptionScope(scheduler: scheduler, origin: host, parentReader: parent)
        let sidecarScope = RemoteCacheHostScheduler.SidecarScope(scheduler: scheduler, origin: host)
        let sidecar = try await scheduler.acquireSidecar(host: host, scope: sidecarScope)
        let pending = Task { try await scheduler.acquireTranscription(host: host, scope: scope, onPreempt: { calls.increment() }) }
        defer { pending.cancel() }
        try await waitForWaiters(1, on: host, scheduler: scheduler)
        sidecar.release()
        let active = try await pending.value
        let queued = Task { try await scheduler.acquireTranscription(host: host, scope: scope, onPreempt: { calls.increment() }) }
        defer { queued.cancel() }
        try await waitForWaiters(1, on: host, scheduler: scheduler)

        scheduler.unregister(parent)
        #expect(calls.value == 1)
        #expect(scheduler.inFlightCount(for: host) == 1)
        active.release()
        do { _ = try await queued.value; Issue.record("Retired transcription received a permit") }
        catch is CancellationError {}
        do {
            _ = try await scheduler.acquireTranscription(host: host, scope: scope, onPreempt: nil)
            Issue.record("Retired route was admitted while a different player was active")
        } catch is CancellationError {}
        #expect(scheduler.waiterCount(for: host) == 0)
    }

    @Test func startupHorizonIsBoundedAndOnlyForPersistentLargeFilesWithoutAMeasurement() throws {
        let size: Int64 = 2 << 30
        let seed = try #require(RemotePlaybackReadAhead.initial(persistent: true, totalLength: size, knownBitrate: nil))
        #expect(seed.targetSeconds == 30)
        #expect(seed.targetBytes == 150_000_000)
        #expect(RemotePlaybackReadAhead.initial(persistent: false, totalLength: size, knownBitrate: nil) == nil)
        #expect(RemotePlaybackReadAhead.initial(persistent: true, totalLength: size - 1, knownBitrate: nil) == nil)
        #expect(RemotePlaybackReadAhead.initial(persistent: true, totalLength: nil, knownBitrate: nil) == nil)
        let measured = try #require(RemotePlaybackReadAhead.initial(persistent: true, totalLength: size, knownBitrate: 6_666_666))
        #expect(measured.targetSeconds == RemotePlaybackReadAhead.defaultTargetSeconds)
        #expect(measured.needsAutomaticUpdate(after: seed, approximate: true))
    }

    @Test func scopedPlayerUpgradesAnExistingGenericFetcherWithoutStartingIO() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root)
        let upstream = RemoteCacheWiringTests.driveFile
        let identity = RemoteCacheIdentity.drive(id: "range-fixture", path: "clip", totalLength: 8192, validator: .etag("a"))
        let first = RemoteCacheDescriptor(identity: identity, upstream: .init(url: upstream),
            options: .init(cacheOnly: true, priority: .background, persistent: true))
        let initial = try #require(await cache.localURL(for: first))
        let fetcher = try #require(await cache.fetcher(for: initial))
        let generic = await fetcher.pacing
        #expect(generic.highWater == 16 << 20)
        #expect(generic.lowWater == 8 << 20)
        #expect(generic.writeQueue == 8 << 20)
        let scoped = RemoteCacheUpstream.Authorizer(quarkFSReadScope: { _ in true }) { _ in nil }
        let player = RemoteCacheDescriptor(identity: identity, upstream: .init(url: upstream, authorize: scoped))
        let local = try #require(await cache.localURL(for: player))
        let same = await cache.fetcher(for: local)
        #expect(same === fetcher)
        #expect(await fetcher.pacing == .quarkFS)
        let host = try #require(RemoteCacheHostScheduler.originKey(for: upstream))
        let scheduler = try #require(cache.hostScheduler)
        #expect(scheduler.hasActivePlayer(for: host))
        let waiting = Task { try await scheduler.acquire(host: host, priority: .background) }
        defer { waiting.cancel() }
        try await waitForWaiters(1, on: host, scheduler: scheduler)
        await cache.release(local)
        let permit = try await waiting.value
        permit.release()
        await cache.release(initial)
        #expect(!scheduler.hasAnyActivePlayer)
    }

    private struct FixtureDrive: RemoteDriveResolving {
        let version: String?
        let stable: URL
        let target: URL
        func owns(_ url: URL) -> Bool { url == stable }
        func driveID(of url: URL) -> String? { owns(url) ? "quarkfs" : nil }
        func providerVersion(for url: URL, driveID: String?) -> String? { version }
        func resolve(_ source: MediaSource) async throws -> MediaSource {
            var source = source
            source.url = target
            return source
        }
    }

    @MainActor
    private func withHarness(_ body: (RemoteCacheWiringTests.Harness) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = try CacheOrigin()
        defer { origin.stop() }
        let base = try await origin.start()
        let h = RemoteCacheWiringTests.Harness(folder: dir, persistHistory: true, origin: origin, base: base)
        do { try await body(h) }
        catch { await h.c.shutdown(); throw error }
        await h.c.shutdown()
    }

    @MainActor
    @Test func onlyGenerationMatchedExtractionCanReadAnUncachedBlockWhileBackgroundIsParked() async throws {
        try await withHarness { h in
            let stable = RemoteCacheWiringTests.driveFile, bytes = RemoteCacheWiringTests.payload()
            let source = MediaSource(url: stable, kind: .url), target = h.base.appendingPathComponent("extract.mkv")
            h.origin.put("/extract.mkv", bytes)
            let drive = FixtureDrive(version: "2.0.2", stable: stable, target: target)
            h.c.drives = drive
            let resolved = try await drive.resolve(source)
            let route = try #require(await h.c.makeRemoteCacheRoute(stable: source, resolved: resolved,
                engine: .mpv, web: nil, token: h.c.generation,
                prefetchedVersion: .init(size: Int64(bytes.count), etag: "extraction-fixture")))
            h.c.adoptRemoteCacheRoute(route)

            let unscoped = try #require(await h.c.transcriptionCacheRoute(for: resolved))
            #expect(unscoped.descriptor.transcriptionScope == nil)
            let notCurrent = await h.c.transcriptionCacheRoute(for: resolved, expectedGeneration: h.c.generation &+ 1)
            #expect(notCurrent == nil)
            let remote = MediaSource(url: stable, kind: .url) // Does not match the adopted loopback origin.
            let foreign = try #require(await h.c.transcriptionCacheRoute(for: remote, expectedGeneration: h.c.generation))
            #expect(foreign.descriptor.transcriptionScope == nil)
            let parkedURL = try #require(await route.cache.localURL(for: unscoped.descriptor))
            let parked = Task { try await RemoteCacheWiringTests.read(parkedURL, range: "bytes=0-1023") }
            defer { parked.cancel() }
            let host = try #require(RemoteCacheHostScheduler.originKey(for: target))
            let scheduler = try #require(route.cache.hostScheduler)
            try await waitForWaiters(1, on: host, scheduler: scheduler)

            let user = try #require(await h.c.transcriptionCacheRoute(for: resolved, expectedGeneration: h.c.generation))
            #expect(user.descriptor.transcriptionScope != nil)
            let local = try #require(await route.cache.localURL(for: user.descriptor))
            let reply = try await RemoteCacheWiringTests.read(local, range: "bytes=0-1023")
            #expect(reply.status == 206 && reply.body == Data(bytes.prefix(1024)))
            #expect(scheduler.waiterCount(for: host) == 1)
            #expect(h.origin.gets == 1)
            await route.cache.release(local)
            await route.cache.release(parkedURL)
            try await waitForWaiters(0, on: host, scheduler: scheduler)
            await h.closeAndRelease()
        }
    }

    @MainActor
    @Test func measuredBitrateReplacesSeedOnTheSameFetcherWithoutStartingAnotherRead() async throws {
        try await withHarness { h in
            let size: Int64 = 2 << 30, stable = RemoteCacheWiringTests.driveFile
            let source = MediaSource(url: stable, kind: .url), target = h.base.appendingPathComponent("large.mkv")
            let drive = FixtureDrive(version: "2.0.2", stable: stable, target: target)
            h.c.drives = drive
            let resolved = try await drive.resolve(source)
            let route = try #require(await h.c.makeRemoteCacheRoute(stable: source, resolved: resolved,
                engine: .mpv, web: nil, token: h.c.generation, prefetchedVersion: .init(size: size, etag: "fixture")))
            let fetcher = try #require(await route.cache.fetcher(for: route.source.url))
            #expect(await fetcher.currentReadAhead()?.targetBytes == 150_000_000)
            h.c.adoptRemoteCacheRoute(route)
            h.c.bufferStatus.begin(generation: h.c.generation, fileSizeBytes: size, durationSeconds: 600,
                                   usesRemoteCache: true, isPersistentCache: true)
            h.c.syncRemoteCacheReadAheadForCurrentItem()
            await h.c.remoteReadAheadControlTask?.value
            #expect(await fetcher.currentReadAhead()?.targetSeconds == 180)
            #expect(h.origin.requests.isEmpty)
            await h.closeAndRelease()
        }
    }

    @MainActor
    @Test func helperVersionAloneCannotReplaceLocalCoverageForCacheOnlyHoverAndSeek() async throws {
        try await withHarness { h in
            let stable = RemoteCacheWiringTests.driveFile, source = MediaSource(url: stable, kind: .url)
            let bytes = RemoteCacheWiringTests.payload()
            for (index, version) in ([nil, "2.0.1", "2.0.2"] as [String?]).enumerated() {
                let name = "range-\(index).mkv", target = h.base.appendingPathComponent(name)
                let drive = FixtureDrive(version: version, stable: stable, target: target)
                h.c.drives = drive
                h.origin.put("/" + name, bytes)
                let resolved = try await drive.resolve(source)
                let route = try #require(await h.c.makeRemoteCacheRoute(stable: source, resolved: resolved,
                    engine: .mpv, web: nil, token: h.c.generation,
                    prefetchedVersion: .init(size: Int64(bytes.count), etag: "fixture-\(index)")))
                let fetcher = try #require(await route.cache.fetcher(for: route.source.url))
                let pacing = await fetcher.pacing
                #expect(pacing.highWater == 64 << 20)
                #expect(pacing.lowWater == 32 << 20)
                #expect(pacing.writeQueue == 32 << 20)
                #expect(route.persistent)
                h.c.adoptRemoteCacheRoute(route)
                #expect(h.c.remoteCacheThumbnailsAvailable)
                #expect(try await RemoteCacheWiringTests.read(route.source.url, range: nil).body == bytes)
                let covered = await route.cache.coveredRanges(for: route.identity)
                #expect(covered == [Int64(0)..<Int64(bytes.count)])
                let before = h.origin.gets
                var hover = route.main
                hover.options = .init(cacheOnly: true, priority: .background, persistent: true)
                let local = try #require(await route.cache.localURL(for: hover))
                #expect(try await RemoteCacheWiringTests.read(local, range: "bytes=1-3").body == Data(bytes[1..<4]))
                await route.cache.release(local)
                #expect(h.origin.gets == before)
                await h.closeAndRelease()
            }
        }
    }
}
