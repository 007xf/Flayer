import Foundation
import Testing
@testable import Flayer

@Suite("Playback ownership and preferences boundaries")
struct Phase1BCohesionTests {
    private actor Records {
        var values = [Int]()
        func record(_ value: Int) { values.append(value) }
    }

    // Bounded deadlock-guard signal: fails fast if a synchronization event never fires instead of hanging.
    private final class BoundedSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var signaled = false
        private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

        func signal() {
            let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
                signaled = true
                let list = Array(waiters.values)
                waiters.removeAll()
                return list
            }
            for waiter in pending { waiter.resume(returning: true) }
        }

        func wait(until deadline: DispatchTime) async -> Bool {
            if lock.withLock({ signaled }) { return true }
            guard DispatchTime.now() < deadline else { return false }
            let id = UUID()
            return await withCheckedContinuation { continuation in
                let alreadySignaled = lock.withLock { () -> Bool in
                    if signaled { return true }
                    waiters[id] = continuation
                    return false
                }
                if alreadySignaled {
                    continuation.resume(returning: true)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { [weak self] in
                    guard let self else { return }
                    let timedOut = self.lock.withLock { self.waiters.removeValue(forKey: id) }
                    timedOut?.resume(returning: false)
                }
            }
        }

        deinit {
            let pending = lock.withLock {
                let list = Array(waiters.values)
                waiters.removeAll()
                return list
            }
            for waiter in pending { waiter.resume(returning: false) }
        }
    }

    private final class AtomicBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ value: Value) { storage = value }
        var value: Value {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    @Test func retiringGenerationCannotPublishOrReleaseItsReplacement() async {
        let calls = Records()
        let started = BoundedSignal()
        let drain = BoundedSignal()
        defer {
            started.signal()
            drain.signal()
        }
        let deadline = DispatchTime.now() + .seconds(5)
        let old = PlaybackGenerationLease(generation: 41, resource: 101) { value in
            await calls.record(value)
            started.signal()
            _ = await drain.wait(until: deadline)
        }
        let next = PlaybackGenerationLease(generation: 42, resource: 102) { await calls.record($0) }
        #expect(old.resource(for: 42) == nil)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<32 { group.addTask { await old.invalidate() } }
            #expect(await started.wait(until: deadline), "release callback did not start within deadline")
            #expect(old.resource(for: 41) == nil)
            #expect(next.resource(for: 42) == 102)
            drain.signal()
        }
        await old.invalidate()
        #expect(await calls.values == [101])
        await next.invalidate()
        #expect(await calls.values == [101, 102])
    }

    @Test func editedAndOriginalClocksRoundTripAtCutsAndAtEnd() {
        let identity = PlaybackTimeMapping(rendition: nil)
        let edited = PlaybackTimeMapping(rendition: .init(disposition: .edited, parts: [
            .init(playlist: Data(), duration: 30, sourceStart: 0, firstSequence: 0),
            .init(playlist: Data(), duration: 50, sourceStart: 40, firstSequence: 2)
        ], skippedSegments: 1, sourceDuration: 90))
        for tick in 0...160 {
            let player = Double(tick) / 2
            #expect(identity.sourceTime(forPlayer: player) == player)
            #expect(identity.playerTime(forSource: player) == player)
            let source = edited.sourceTime(forPlayer: player)
            #expect(source == (player < 30 ? player : player + 10))
            #expect(edited.playerTime(forSource: source) == player)
        }
        for source in 30..<40 { #expect(edited.playerTime(forSource: Double(source)) == 30) }
        #expect(identity.sourceDuration(playerDuration: nil) == nil)
        #expect(edited.sourceDuration(playerDuration: 80) == 90)
    }

    @Test func parentCancellationReachesTheDirectoryWorker() async {
        let entered = BoundedSignal()
        let gate = BoundedSignal()
        let observed = BoundedSignal()
        let observedCancelled = AtomicBox<[Bool]>([])
        defer {
            entered.signal()
            gate.signal()
            observed.signal()
        }
        let deadline = DispatchTime.now() + .seconds(5)
        let job = Task {
            try await PlaybackDirectoryProbe.run {
                entered.signal()
                await withTaskCancellationHandler {
                    _ = await gate.wait(until: deadline)
                } onCancel: {
                    gate.signal()
                }
                observedCancelled.value.append(Task.isCancelled)
                observed.signal()
                try Task.checkCancellation()
                return 1
            }
        }
        #expect(await entered.wait(until: deadline), "directory worker never entered within deadline")
        job.cancel()
        switch await job.result {
        case .success: Issue.record("Published a cancelled directory result")
        case .failure(let error): #expect(error is CancellationError)
        }
        #expect(await observed.wait(until: deadline), "directory worker did not report cancellation within deadline")
        #expect(observedCancelled.value == [true])
    }

    @MainActor
    @Test func supersededOrCancelledDirectoryOpenCannotMutateCoordinatorState() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Flayer-probe-stale-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let mediaDir = root.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: false)
        try Data().write(to: mediaDir.appendingPathComponent("01.mp4"))

        let defaults = FlayerInMemoryDefaults()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let playlist = PlaylistStore(fileURL: root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let coordinator = PlaybackCoordinator(
            configuration: .init(audioEnabled: false, persistHistory: false, playbackRangeStorageURL: root.appendingPathComponent("ranges.json")),
            playlist: playlist,
            library: library,
            commandDefaults: defaults
        )
        defer {
            coordinator.close()
            library.close()
        }

        // 1. Main open superseded by close() while off-actor directory probe is in flight:
        //    must reject stale generation before mutating originalSource or playlist.
        let enteredOpen = BoundedSignal()
        let releaseOpen = BoundedSignal()
        defer {
            enteredOpen.signal()
            releaseOpen.signal()
        }
        let deadline = DispatchTime.now() + .seconds(5)
        coordinator.directoryProbeAfterScan = {
            enteredOpen.signal()
            _ = await releaseOpen.wait(until: deadline)
        }
        let staleOpen = Task { @MainActor in
            try await coordinator.open(.init(source: .folder(mediaDir)))
        }
        #expect(await enteredOpen.wait(until: deadline), "folder probe did not reach afterScan hook")
        coordinator.close()
        releaseOpen.signal()
        switch await staleOpen.result {
        case .success: Issue.record("Superseded folder open mutated coordinator instead of cancelling")
        case .failure(let error): #expect(error is CancellationError)
        }
        #expect(coordinator.originalSource == nil)
        #expect(coordinator.playlist.items.isEmpty)

        // 2. Append-to-playlist cancelled while off-actor directory probe is in flight:
        //    must not append stale probe results to playlist.
        let enteredAppend = BoundedSignal()
        let releaseAppend = BoundedSignal()
        defer {
            enteredAppend.signal()
            releaseAppend.signal()
            coordinator.directoryProbeAfterScan = nil
            coordinator.directoryProbeAfterReturn = nil
        }
        coordinator.directoryProbeAfterScan = {
            enteredAppend.signal()
            _ = await releaseAppend.wait(until: deadline)
        }
        let cancelledAppend = Task { @MainActor in
            try await coordinator.open(.init(source: .folder(mediaDir), appendToPlaylist: true))
        }
        #expect(await enteredAppend.wait(until: deadline), "append folder probe did not reach afterScan hook")
        cancelledAppend.cancel()
        releaseAppend.signal()
        switch await cancelledAppend.result {
        case .success: Issue.record("Cancelled appendToPlaylist mutated playlist instead of cancelling")
        case .failure(let error): #expect(error is CancellationError)
        }
        #expect(coordinator.playlist.items.isEmpty)
        coordinator.directoryProbeAfterScan = nil

        // 3. Append-to-playlist cancelled on @MainActor strictly AFTER PlaybackDirectoryProbe.run
        //    has already passed its internal cancellation check and returned results:
        //    proves plainSources()/open() @MainActor cancellation guard itself blocks playlist.add.
        let enteredAfterReturn = BoundedSignal()
        let releaseAfterReturn = BoundedSignal()
        defer {
            enteredAfterReturn.signal()
            releaseAfterReturn.signal()
        }
        coordinator.directoryProbeAfterReturn = { @MainActor in
            enteredAfterReturn.signal()
            _ = await releaseAfterReturn.wait(until: deadline)
        }
        let postProbeCancelledAppend = Task { @MainActor in
            try await coordinator.open(.init(source: .folder(mediaDir), appendToPlaylist: true))
        }
        #expect(await enteredAfterReturn.wait(until: deadline), "append folder open did not reach @MainActor afterReturn hook")
        postProbeCancelledAppend.cancel()
        releaseAfterReturn.signal()
        switch await postProbeCancelledAppend.result {
        case .success: Issue.record("Post-probe @MainActor cancelled appendToPlaylist mutated playlist instead of cancelling")
        case .failure(let error): #expect(error is CancellationError)
        }
        #expect(coordinator.playlist.items.isEmpty)
        coordinator.directoryProbeAfterReturn = nil
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Flayer-cohesion-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try body(root)
    }

    @Test func directoryWalkStopsAtAnEntryBoundary() throws {
        try withDirectory { root in
            for index in 0..<12 { try Data().write(to: root.appendingPathComponent("\(index).mp4")) }
            #expect(PlaybackCoordinator.folderMediaFiles(in: root).count == 12)
            var checks = 0
            #expect(throws: CancellationError.self) {
                try PlaybackCoordinator.scanFolder(in: root) {
                    checks += 1
                    if checks == 4 { throw CancellationError() }
                }
            }
            #expect(checks == 4)
        }
    }

    @Test func playlistProbePreservesCodecOrderMetadataAndReadErrors() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Flayer-playlist-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let playlist = root.appendingPathComponent("queue.m3u")
        let raw = "#EXTM3U\n#EXTINF:10,Second\n02.mp4\n#EXTINF:12,First\n01.mp4\n"
        try Data(raw.utf8).write(to: playlist)
        let expected = try PlaylistCodec.parse(url: playlist).map(\.source)
        let probed = try await PlaybackDirectoryProbe.playlist(at: playlist)
        try #require(probed.count == 2 && probed.count == expected.count)
        for (var actual, reference) in zip(probed, expected) {
            actual.id = reference.id // Independent parser calls assign independent row UUIDs.
            #expect(actual == reference)
        }
        let missing = root.appendingPathComponent("absent.m3u")
        do { _ = try await PlaybackDirectoryProbe.playlist(at: missing); Issue.record("Accepted missing playlist") }
        catch PlaylistError.unreadable(let file) { #expect(file == missing) }
    }

    @MainActor @Test func atomicPrivateWriteAndCorruptImportKeepPreviousSnapshot() throws {
        try withDirectory { root in
            let fm = FileManager.default
            let file = root.appendingPathComponent("preferences.json")
            let seed = Data(#"{"autoplay":true}"#.utf8)
            try seed.write(to: file)
            let old = try FileHandle(forReadingFrom: file)
            defer { try? old.close() }
            let store = FlayerPreferencesStore(
                fileURL: file,
                mediaServerTokens: MemoryMediaServerTokenStore([:]),
                endMediaServerSession: { _, _, _ in }
            )
            store.value.autoplay = false
            let current = try Data(contentsOf: file)
            #expect(try !JSONDecoder().decode(FlayerPreferences.self, from: current).autoplay)
            #expect(try old.readToEnd() == seed)
            let attrs = try fm.attributesOfItem(atPath: file.path)
            #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let snapshot = store.value
            let imported = root.appendingPathComponent("import.json")
            try Data("{".utf8).write(to: imported)
            #expect(throws: (any Error).self) { try store.importFile(imported) }
            #expect(store.value == snapshot)
            #expect(try Data(contentsOf: file) == current)
            try Data(#"{"vodEnabled":true,"autoplay":true}"#.utf8).write(to: imported)
            try store.importFile(imported)
            #expect(store.value.autoplay && !store.value.vodEnabled)
            #expect(FlayerPreferencesPersistence.load(at: file).vodEnabled == false)
        }
    }

    @MainActor @Test func failedDurableCommitDoesNotPublishOrLeaveStagingFile() throws {
        try withDirectory { root in
            let fm = FileManager.default
            let destination = root.appendingPathComponent("preferences.json", isDirectory: true)
            let store = FlayerPreferencesStore(
                fileURL: destination,
                mediaServerTokens: MemoryMediaServerTokenStore([:]),
                endMediaServerSession: { _, _, _ in }
            )
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            let original = store.value
            var changed = original
            changed.vodEnabled = !changed.vodEnabled
            #expect(throws: VodSupplyError.self) { try store.commitVodSupply(changed) }
            #expect(store.value == original)
            #expect(try fm.contentsOfDirectory(atPath: root.path) == ["preferences.json"])
        }
    }
}
