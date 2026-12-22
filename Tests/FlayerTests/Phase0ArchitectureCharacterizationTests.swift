import Foundation
import Testing
@testable import Flayer

@MainActor
private final class Phase0BoolBox {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

@MainActor
private final class Phase0NoopNowPlaying: PlaybackNowPlayingRegistration {
    func stop() {}
}

private final class Phase0FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private enum Phase0GateTestError: Error, Equatable {
    case boom
}

@MainActor
@Suite("Phase 0 architecture characterization", .serialized)
struct Phase0ArchitectureCharacterizationTests {

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makePreferencesStore(at fileURL: URL) -> FlayerPreferencesStore {
        FlayerPreferencesStore(
            fileURL: fileURL,
            mediaServerTokens: MemoryMediaServerTokenStore([:]),
            endMediaServerSession: { _, _, _ in }
        )
    }

    // MARK: - 1. LiveDriveWatchStore dynamic recordsHistory toggle

    @Test func liveDriveWatchStoreRefusesWritesWhenRecordsHistoryFlipsTrueToFalse() async throws {
        let root = try makeTempDirectory("Phase0DriveWatch")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer {
            library.close()
            try? FileManager.default.removeItem(at: root)
        }

        let db = try #require(library.database)
        let history = Phase0BoolBox(true)
        let store = LiveDriveWatchStore(library: library, recordsHistory: { history.value })

        var episode1 = MediaSource(url: URL(string: "https://drive.example.invalid/dav/Show/Ep01.mkv")!, kind: .url, title: "Ep01")
        episode1.driveID = "webdav-char"
        var episode2 = MediaSource(url: URL(string: "https://drive.example.invalid/dav/Show/Ep02.mkv")!, kind: .url, title: "Ep02")
        episode2.driveID = "webdav-char"
        let path1 = MediaLibrary.playbackPath(for: episode1)
        let path2 = MediaLibrary.playbackPath(for: episode2)

        // With history enabled, marking writes to the library and is observable via watchStates.
        let initialMark = await store.setWatched([episode1], watched: true)
        #expect(initialMark == DriveMarkResult(marked: [path1]))
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 1)
        let beforeFlip = await store.watchStates(for: [path1, path2])
        #expect(beforeFlip[path1]?.watched == true)
        #expect(beforeFlip[path2] == nil)

        // Flip recordsHistory true -> false dynamically on the same store instance.
        history.value = false

        // Both new inserts, mutations of existing rows, and empty batches must be refused without disk writes.
        #expect(await store.setWatched([episode2], watched: true) == .refusedHistoryOff)
        #expect(await store.setWatched([episode1], watched: false) == .refusedHistoryOff)
        #expect(await store.setWatched([], watched: true) == .refusedHistoryOff)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 1)

        let whileOff = await store.watchStates(for: [path1, path2])
        #expect(whileOff[path1]?.watched == true)
        #expect(whileOff[path2] == nil)

        // Flipping false -> true restores write capability on the same store instance.
        history.value = true
        let resumedMark = await store.setWatched([episode2], watched: true)
        #expect(resumedMark == DriveMarkResult(marked: [path2]))
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 2)
        let afterResume = await store.watchStates(for: [path1, path2])
        #expect(afterResume[path2]?.watched == true)
    }

    // MARK: - 2. FlayerUpdateChecker injected closures, scheduling & announcements

    private static func releaseResponse(tag: String, notes: String? = "Release notes") -> FlayerUpdateChecker.Response {
        struct Payload: Encodable {
            let tag_name: String
            let html_url: String
            let published_at: String
            let body: String?
        }
        let payload = Payload(
            tag_name: tag,
            html_url: "https://github.com/007xf/Flayer/releases/tag/\(tag)",
            published_at: "2026-06-01T00:00:00Z",
            body: notes
        )
        return .init(statusCode: 200, data: try! JSONEncoder().encode(payload))
    }

    @Test func updateCheckerSchedulesAutomaticAndManualChecksViaInjectedClosures() async throws {
        var now = Date(timeIntervalSince1970: 1_780_000_000)
        var schedule = FlayerUpdateChecker.Schedule(automaticEnabled: true, lastCheck: nil, lastAnnouncedVersion: nil)
        var recordedChecks: [Date] = []
        var recordedAnnouncements: [String] = []

        actor ReplyQueue {
            private var replies: [FlayerUpdateChecker.Response]
            private(set) var callCount = 0
            init(_ replies: [FlayerUpdateChecker.Response]) { self.replies = replies }
            func next() -> FlayerUpdateChecker.Response {
                callCount += 1
                return replies.removeFirst()
            }
        }

        let replies = ReplyQueue([
            Self.releaseResponse(tag: "v0.8.0+build.7"),
            Self.releaseResponse(tag: "v0.8.0"),
            Self.releaseResponse(tag: "v0.8.1+meta.2"),
            Self.releaseResponse(tag: "v0.8.2"),
            Self.releaseResponse(tag: "v0.8.2"),
        ])

        let checker = FlayerUpdateChecker(
            runningVersion: "0.7.0",
            readSchedule: { schedule },
            recordCheck: { date in
                schedule.lastCheck = date
                recordedChecks.append(date)
            },
            recordAnnouncement: { version in
                schedule.lastAnnouncedVersion = version
                recordedAnnouncements.append(version)
            },
            clock: { now },
            isUITest: { false },
            isSnapshot: { false },
            transport: { _, _ in await replies.next() }
        )

        // 1. Automatic check due immediately when lastCheck == nil: records check, queues notice, defers announcement.
        let firstAuto = await checker.checkAutomaticallyIfDue()
        guard case .newerAvailable(let autoRelease) = firstAuto else {
            Issue.record("Expected newerAvailable from automatic check, got \(String(describing: firstAuto))")
            return
        }
        #expect(autoRelease.version == "0.8.0+build.7")
        #expect(recordedChecks == [now])
        #expect(recordedAnnouncements.isEmpty)
        #expect(checker.pendingAutomaticNotice?.version == "0.8.0+build.7")

        // Consuming the automatic notice records the version without build metadata once.
        let taken = checker.takeAutomaticNotice()
        #expect(taken?.version == "0.8.0+build.7")
        #expect(checker.pendingAutomaticNotice == nil)
        #expect(checker.takeAutomaticNotice() == nil)
        #expect(recordedAnnouncements == ["0.8.0"])

        // 2. Before automaticInterval elapses, automatic check is skipped without calling transport.
        now += FlayerUpdateChecker.automaticInterval - 1
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        #expect(await replies.callCount == 1)

        // 3. At exact interval, automatic check runs again, but already-announced 0.8.0 does not re-queue a notice.
        now += 1
        let secondAuto = await checker.checkAutomaticallyIfDue()
        guard case .newerAvailable = secondAuto else {
            Issue.record("Expected newerAvailable on second due automatic check")
            return
        }
        #expect(await replies.callCount == 2)
        #expect(recordedChecks.count == 2)
        #expect(checker.pendingAutomaticNotice == nil)
        #expect(recordedAnnouncements == ["0.8.0"])

        // 4. Manual check bypasses both automaticEnabled == false and the 7-day interval, recording announcement immediately.
        schedule.automaticEnabled = false
        now += 60
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        let manualResult = await checker.checkManually()
        guard case .newerAvailable(let manualRelease) = manualResult else {
            Issue.record("Expected newerAvailable from manual check")
            return
        }
        #expect(manualRelease.version == "0.8.1+meta.2")
        #expect(recordedChecks.count == 3)
        #expect(recordedAnnouncements == ["0.8.0", "0.8.1"])
        #expect(checker.pendingAutomaticNotice == nil)

        // 5. A manual check that sees the same or newer version clears an unconsumed pendingAutomaticNotice.
        schedule.automaticEnabled = true
        now += FlayerUpdateChecker.automaticInterval
        _ = await checker.checkAutomaticallyIfDue()
        #expect(checker.pendingAutomaticNotice?.version == "0.8.2")
        #expect(recordedAnnouncements == ["0.8.0", "0.8.1"])

        _ = await checker.checkManually()
        #expect(checker.pendingAutomaticNotice == nil)
        #expect(recordedAnnouncements == ["0.8.0", "0.8.1", "0.8.2"])
        #expect(await replies.callCount == 5)
    }

    @Test func updateCheckerDeduplicatesInFlightManualAndSkipsOverlappingAutomaticCheck() async {
        let now = Date(timeIntervalSince1970: 1_781_000_000)
        var schedule = FlayerUpdateChecker.Schedule(automaticEnabled: true, lastCheck: nil, lastAnnouncedVersion: nil)
        var checks: [Date] = []
        var announcements: [String] = []
        let transportCount = Phase0FlagBox()

        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let (responseStream, yieldResponse) = AsyncStream<FlayerUpdateChecker.Response>.makeStream()

        let checker = FlayerUpdateChecker(
            runningVersion: "0.7.0",
            readSchedule: { schedule },
            recordCheck: { schedule.lastCheck = $0; checks.append($0) },
            recordAnnouncement: { schedule.lastAnnouncedVersion = $0; announcements.append($0) },
            clock: { now },
            isUITest: { false },
            isSnapshot: { false },
            transport: { _, _ in
                transportCount.increment()
                markStarted.yield(())
                var iterator = responseStream.makeAsyncIterator()
                return await iterator.next() ?? .init(statusCode: 503)
            }
        )

        let manual1 = Task { await checker.checkManually() }
        var startedIter = started.makeAsyncIterator()
        _ = await startedIter.next()
        #expect(checker.isChecking)

        // Overlapping automatic check returns nil immediately; second manual check attaches to inFlight before we yield.
        #expect(await checker.checkAutomaticallyIfDue() == nil)
        var manual2: Task<FlayerUpdateChecker.Result, Never>!
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            manual2 = Task { @MainActor in
                entered.resume()
                return await checker.checkManually()
            }
        }

        yieldResponse.yield(Self.releaseResponse(tag: "v0.9.0"))
        yieldResponse.finish()
        markStarted.finish()

        let r1 = await manual1.value
        let r2 = await manual2.value
        #expect(r1 == r2)
        if case .newerAvailable(let rel) = r1 {
            #expect(rel.version == "0.9.0")
        } else {
            Issue.record("Expected newerAvailable from shared in-flight manual checks")
        }
        #expect(transportCount.value == 1)
        #expect(checks == [now])
        #expect(announcements == ["0.9.0"])
        #expect(!checker.isChecking)
    }

    // MARK: - 3. FlayerPreferencesStore persistence, fallback, offline WebDAV grant/revoke, VOD import guard

    @Test func preferencesStoreSavesAtomicallyWithPrivatePermissionsAndReloads() throws {
        let root = try makeTempDirectory("Phase0PrefsAtomic")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("nested/preferences.json")

        let store = makePreferencesStore(at: file)
        var updated = store.value
        updated.autoplay = false
        updated.seekStepShort = 12.5
        updated.subtitleLanguages = "ja, en"
        updated.onlinePosterMatching = false
        store.value = updated

        // Staging files must be cleaned up after atomic rename and file mode must be 0600.
        let parent = file.deletingLastPathComponent()
        let entries = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        #expect(entries == ["preferences.json"])

        var st = stat()
        #expect(stat(file.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        #expect(FlayerPreferencesStore.storedOnlinePosterMatching(at: file) == false)

        let reloaded = makePreferencesStore(at: file)
        #expect(reloaded.value.autoplay == false)
        #expect(reloaded.value.seekStepShort == 12.5)
        #expect(reloaded.value.subtitleLanguages == "ja, en")
        #expect(reloaded.value.onlinePosterMatching == false)
    }

    @Test func preferencesStoreFallsBackToDefaultsOnCorruptJSONAndRecoversOnWrite() throws {
        let root = try makeTempDirectory("Phase0PrefsCorrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        try Data("{corrupt json !!!".utf8).write(to: file)

        let store = makePreferencesStore(at: file)
        let defaults = FlayerPreferences()
        #expect(store.value == defaults)
        #expect(store.value.autoplay == true)
        #expect(store.value.persistHistory == true)
        #expect(store.value.vodEnabled == false)
        #expect(store.value.onlinePosterMatching && !store.value.allowsOnlinePosterMatching)
        #expect(!FlayerPreferencesStore.storedOnlinePosterMatching(at: file))

        // Subsequent save atomically replaces the corrupt file with valid JSON.
        store.value.seekStepLong = 45.0
        let recovered = makePreferencesStore(at: file)
        #expect(recovered.value.seekStepLong == 45.0)
        #expect(recovered.value.autoplay == true)
        #expect(recovered.value.onlinePosterMatching && !recovered.value.allowsOnlinePosterMatching)
        #expect(!FlayerPreferencesStore.storedOnlinePosterMatching(at: file), "a repaired file is not a consent response")
        OnlinePosterConsentFixture.accept(recovered)
        #expect(FlayerPreferencesStore.storedOnlinePosterMatching(at: file))
    }

    @Test func preferencesStoreOfflineWebDAVGrantAndRevokeLifecycle() throws {
        let root = try makeTempDirectory("Phase0OfflineWebDAV")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let store = makePreferencesStore(at: file)

        let server = FlayerWebDAVServer(
            id: UUID(),
            name: "Personal DAV",
            baseURL: URL(string: "https://dav.example.invalid/library/")!,
            userName: "viewer"
        )
        let insecureServer = FlayerWebDAVServer(
            id: UUID(),
            name: "Plain HTTP Auth DAV",
            baseURL: URL(string: "http://127.0.0.1:8080/library/")!,
            userName: "viewer"
        )

        // 1. Unsaved server is playbackOnly and cannot be granted.
        #expect(store.offlineExportPermission(for: server) == .playbackOnly)
        #expect(throws: OfflineEpisodeError.notFound) {
            try store.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        }

        // 2. Saved server while vodEnabled == false rejects grant and source creation with .disabled.
        store.value.webDAVServers = [server, insecureServer]
        #expect(throws: OfflineEpisodeError.disabled) {
            try store.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        }
        #expect(throws: OfflineEpisodeError.disabled) {
            _ = try store.offlineSource(for: server)
        }

        // 3. With vodEnabled == true: insecure authenticated HTTP is unsupported; ungranted HTTPS requires permission.
        store.value.vodEnabled = true
        #expect(throws: OfflineEpisodeError.unsupported) {
            try store.setOfflineExportPermission(.clearPersonalFileExport, for: insecureServer)
        }
        #expect(throws: OfflineEpisodeError.permissionRequired) {
            _ = try store.offlineSource(for: server)
        }

        // 4. Granting clearPersonalFileExport persists across reload and yields an active revocable source.
        try store.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        #expect(store.offlineExportPermission(for: server) == .clearPersonalFileExport)
        #expect(makePreferencesStore(at: file).offlineExportPermission(for: server) == .clearPersonalFileExport)

        let source1 = try store.offlineSource(for: server)
        let grant1 = try #require(source1.savedGrant)
        let episodeRef = OfflineEpisodeRef(mediaID: 42, url: URL(string: "https://dav.example.invalid/library/Show/Ep01.mkv")!)
        #expect(grant1.isActive)
        #expect(source1.isEligible(episodeRef))

        let revokeCounter1 = Phase0FlagBox()
        _ = grant1.onRevoke { revokeCounter1.increment() }

        // Revoking permission via playbackOnly immediately invalidates the live grant and triggers callback once.
        try store.setOfflineExportPermission(.playbackOnly, for: server)
        #expect(store.offlineExportPermission(for: server) == .playbackOnly)
        #expect(!grant1.isActive)
        #expect(!source1.isEligible(episodeRef))
        #expect(revokeCounter1.value == 1)
        #expect(store.offlineSourceGrants[server.offlineExportBinding] == nil)

        // Registering onRevoke on an already-revoked grant fires immediately.
        let lateCallbackCounter = Phase0FlagBox()
        _ = grant1.onRevoke { lateCallbackCounter.increment() }
        #expect(lateCallbackCounter.value == 1)

        // 5. Turning vodEnabled off revokes active grants, and an old grant never reactivates after re-opt-in.
        try store.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        let source2 = try store.offlineSource(for: server)
        let grant2 = try #require(source2.savedGrant)
        #expect(grant2 !== grant1)
        let revokeCounter2 = Phase0FlagBox()
        _ = grant2.onRevoke { revokeCounter2.increment() }

        store.value.vodEnabled = false
        #expect(!grant2.isActive)
        #expect(!source2.isEligible(episodeRef))
        #expect(revokeCounter2.value == 1)

        store.value.vodEnabled = true
        #expect(!grant2.isActive)
        #expect(!source2.isEligible(episodeRef))

        // 6. Turning offlinePrefetchEnabled from true -> false revokes active grants.
        store.value.offlinePrefetchEnabled = true
        let source3 = try store.offlineSource(for: server)
        let grant3 = try #require(source3.savedGrant)
        #expect(grant3.isActive)
        store.value.offlinePrefetchEnabled = false
        #expect(!grant3.isActive)
        #expect(!source3.isEligible(episodeRef))

        // 7. Removing the server revokes its active grant and prunes its persisted offlineWebDAVGrants entry.
        let source4 = try store.offlineSource(for: server)
        let grant4 = try #require(source4.savedGrant)
        #expect(grant4.isActive)
        store.value.webDAVServers = []
        #expect(!grant4.isActive)
        #expect(store.value.offlineWebDAVGrants == nil)
        #expect(store.offlineExportPermission(for: server) == .playbackOnly)
    }

    @Test func preferencesStoreVodOptInImportGuardBlocksUnauthorizedEnableButAllowsDisable() throws {
        let root = try makeTempDirectory("Phase0VodImportGuard")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("preferences.json")
        let enableImport = root.appendingPathComponent("enable-vod.json")
        let disableImport = root.appendingPathComponent("disable-vod.json")

        let store = makePreferencesStore(at: file)
        #expect(store.value.vodEnabled == false)

        // A file with vodEnabled=true and nonportable local switches must NOT enable VOD locally,
        // while portable preferences (autoplay, seekStepShort) are still imported.
        try Data(#"""
        {
          "vodEnabled": true,
          "cinemaEnabled": true,
          "offlinePrefetchEnabled": true,
          "offlineWebDAVGrants": ["forged-binding"],
          "autoplay": false,
          "seekStepShort": 9.0
        }
        """#.utf8).write(to: enableImport)

        try store.importFile(enableImport)
        #expect(store.value.vodEnabled == false)
        #expect(store.value.cinemaEnabled == false)
        #expect(store.value.offlinePrefetchEnabled == false)
        #expect(store.value.offlineWebDAVGrants == nil)
        #expect(store.value.autoplay == false)
        #expect(store.value.seekStepShort == 9.0)

        // Once the user locally opts into VOD, importing a file with vodEnabled=true preserves it,
        // and importing a file with vodEnabled=false is allowed to turn it off.
        store.value.vodEnabled = true
        try store.importFile(enableImport)
        #expect(store.value.vodEnabled == true)

        try Data(#"{"vodEnabled": false, "seekStepLong": 42.0}"#.utf8).write(to: disableImport)
        try store.importFile(disableImport)
        #expect(store.value.vodEnabled == false)
        #expect(store.value.seekStepLong == 42.0)
    }

    // MARK: - 4. SerialGate FIFO, error propagation, and waiter cancellation

    /// Starts a `@MainActor` task that synchronously reaches `SerialGate.run` (and enqueues its continuation
    /// while the gate is held) before returning the task handle. Zero sleeps, deterministic on `@MainActor`.
    private func enqueueOnGate<T: Sendable>(
        _ gate: SerialGate,
        body: @escaping @MainActor () async throws -> T
    ) async -> Task<T, Error> {
        var task: Task<T, Error>!
        await withCheckedContinuation { (enqueued: CheckedContinuation<Void, Never>) in
            task = Task { @MainActor in
                enqueued.resume()
                return try await gate.run { try await body() }
            }
        }
        return task
    }

    @Test func serialGateExecutesWaitersStrictlyFIFOAndExclusively() async throws {
        let gate = SerialGate()
        var trace: [String] = []
        var active = 0
        var maxActive = 0
        var releaseHolder: CheckedContinuation<Void, Never>?
        var holder: Task<Void, Never>!
        await withCheckedContinuation { (holderEntered: CheckedContinuation<Void, Never>) in
            holder = Task { @MainActor in
                await gate.run {
                    active += 1
                    maxActive = max(maxActive, active)
                    trace.append("enter-0")
                    holderEntered.resume()
                    await withCheckedContinuation { releaseHolder = $0 }
                    trace.append("exit-0")
                    active -= 1
                }
            }
        }

        let waiter1 = await enqueueOnGate(gate) {
            active += 1
            maxActive = max(maxActive, active)
            trace.append("enter-1")
            await Task.yield()
            trace.append("exit-1")
            active -= 1
            return 1
        }
        let waiter2 = await enqueueOnGate(gate) {
            active += 1
            maxActive = max(maxActive, active)
            trace.append("enter-2")
            await Task.yield()
            trace.append("exit-2")
            active -= 1
            return 2
        }
        let waiter3 = await enqueueOnGate(gate) {
            active += 1
            maxActive = max(maxActive, active)
            trace.append("enter-3")
            trace.append("exit-3")
            active -= 1
            return 3
        }

        #expect(trace == ["enter-0"])
        releaseHolder?.resume()

        await holder.value
        #expect(try await waiter1.value == 1)
        #expect(try await waiter2.value == 2)
        #expect(try await waiter3.value == 3)
        #expect(maxActive == 1)
        #expect(trace == ["enter-0", "exit-0", "enter-1", "exit-1", "enter-2", "exit-2", "enter-3", "exit-3"])
    }

    @Test func serialGatePropagatesErrorsWithoutDeadlockingSubsequentWaiters() async throws {
        let gate = SerialGate()
        var releaseHolder: CheckedContinuation<Void, Never>?
        var holder: Task<Void, Never>!
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            holder = Task { @MainActor in
                await gate.run {
                    entered.resume()
                    await withCheckedContinuation { releaseHolder = $0 }
                }
            }
        }

        let throwingWaiter: Task<String, Error> = await enqueueOnGate(gate) {
            throw Phase0GateTestError.boom
        }
        let nextWaiter: Task<String, Error> = await enqueueOnGate(gate) {
            "after-error"
        }

        releaseHolder?.resume()
        await holder.value

        do {
            _ = try await throwingWaiter.value
            Issue.record("Expected Phase0GateTestError.boom to propagate")
        } catch let error as Phase0GateTestError {
            #expect(error == .boom)
        }

        #expect(try await nextWaiter.value == "after-error")

        // Gate must be unlocked and immediately reusable after all waiters drain.
        let fresh = await gate.run { "recovered" }
        #expect(fresh == "recovered")
    }

    @Test func serialGateCancelledWaiterReceivesCancelledStateAndReleasesSubsequentWaiters() async throws {
        let gate = SerialGate()
        var releaseHolder: CheckedContinuation<Void, Never>?
        var cancelledWaiterEntered = false
        var observedCancelledInBody = false
        var order: [String] = []
        var holder: Task<Void, Never>!
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            holder = Task { @MainActor in
                await gate.run {
                    order.append("holder")
                    entered.resume()
                    await withCheckedContinuation { releaseHolder = $0 }
                }
            }
        }

        let cancelledWaiter: Task<String, Error> = await enqueueOnGate(gate) {
            cancelledWaiterEntered = true
            observedCancelledInBody = Task.isCancelled
            order.append("cancelled-entered")
            try Task.checkCancellation()
            return "unexpected"
        }
        let survivorWaiter: Task<String, Error> = await enqueueOnGate(gate) {
            order.append("survivor")
            return "survived"
        }

        // Cancel while still queued behind holder: SerialGate uses withCheckedContinuation, so the waiter
        // stays queued until its turn arrives, then observes Task.isCancelled and hands off cleanly.
        cancelledWaiter.cancel()
        await Task.yield()
        #expect(!cancelledWaiterEntered)
        #expect(order == ["holder"])

        releaseHolder?.resume()
        await holder.value

        do {
            _ = try await cancelledWaiter.value
            Issue.record("Expected CancellationError from cancelled waiter")
        } catch is CancellationError {
            // expected
        }

        #expect(cancelledWaiterEntered)
        #expect(observedCancelledInBody)
        #expect(try await survivorWaiter.value == "survived")
        #expect(order == ["holder", "cancelled-entered", "survivor"])
        #expect(await gate.run { "post-cancel-ok" } == "post-cancel-ok")
    }

    // MARK: - 5. PlaybackCoordinator.vodSourceSeconds identity without HLS lease

    @Test func playbackCoordinatorVodSourceSecondsIsIdentityWhenNoHLSLeaseIsActive() async throws {
        let root = try makeTempDirectory("Phase0PlaybackCoord")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let playlist = PlaylistStore(
            fileURL: root.appendingPathComponent("queue.json"),
            preferences: nil,
            persistHistory: false
        )
        let config = PlaybackCoordinatorConfiguration(
            defaultEngine: .mpv,
            softwareRendering: true,
            audioEnabled: false,
            persistHistory: false,
            playbackRangeStorageURL: nil
        )
        let coordinator = PlaybackCoordinator(
            configuration: config,
            playlist: playlist,
            library: library,
            commandDefaults: FlayerInMemoryDefaults(),
            installsCommandRuntime: false,
            makeNowPlaying: { _ in Phase0NoopNowPlaying() }
        )
        defer {
            library.close()
            try? FileManager.default.removeItem(at: root)
        }

        #expect(coordinator.vodHLSLease == nil)
        for sample in [0.0, 0.25, 12.5, 1_845.75, -10.0, Double.infinity, -Double.infinity] {
            #expect(coordinator.vodSourceSeconds(atPlayerTime: sample) == sample)
        }
        #expect(coordinator.vodSourceSeconds(atPlayerTime: .nan).isNaN)

        await coordinator.shutdown()
    }
}
