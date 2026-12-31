import Foundation
import Testing
import os
@testable import Flayer

struct DrivePictureStatusOrderTests {
    private static func remoteIdentity(driveID: String = "drive-a", name: String) -> DriveFileIdentity {
        let url = URL(string: "https://example.com/\(driveID)/\(name)")!
        var source = MediaSource(url: url, kind: .url)
        source.driveID = driveID
        return DriveFileIdentity(
            source: .remote(driveID: driveID),
            libraryPath: DriveFileIdentity.libraryPath(for: source),
            size: 4_000_000,
            modified: Date(timeIntervalSince1970: 1_750_000_000)
        )
    }

    private static func remoteRequest(driveID: String = "drive-a", name: String, order: Int) -> DrivePictureRequest {
        let url = URL(string: "https://example.com/\(driveID)/\(name)")!
        var source = MediaSource(url: url, kind: .url)
        source.driveID = driveID
        let identity = DriveFileIdentity(
            source: .remote(driveID: driveID),
            libraryPath: DriveFileIdentity.libraryPath(for: source),
            size: 4_000_000,
            modified: Date(timeIntervalSince1970: 1_750_000_000)
        )
        return DrivePictureRequest(identity: identity, source: source, order: order)
    }

    /// Launches all blocks on concurrent global queue threads and waits until every block has returned.
    /// No sleeps or fixed waits: all workers arrive at a barrier and start together.
    private static func runConcurrently(_ blocks: [(qos: DispatchQoS.QoSClass, work: @Sendable () -> Void)]) async {
        guard !blocks.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = DispatchGroup()
            let start = DispatchSemaphore(value: 0)
            let done = DispatchGroup()
            for entry in blocks {
                ready.enter()
                done.enter()
                DispatchQueue.global(qos: entry.qos).async {
                    ready.leave()
                    start.wait()
                    entry.work()
                    done.leave()
                }
            }
            ready.notify(queue: .global(qos: .userInteractive)) {
                for _ in 0..<blocks.count { start.signal() }
            }
            done.notify(queue: .global(qos: .userInteractive)) {
                continuation.resume()
            }
        }
    }

    private static func runConcurrently(_ blocks: [@Sendable () -> Void]) async {
        await runConcurrently(blocks.map { (.userInitiated, $0) })
    }

    /// Synchronous racers, consumer joins and termination cleanup share one watchdog.
    private static func runConcurrentlyWithDeadline(
        timeoutSeconds: Double,
        _ blocks: [(qos: DispatchQoS.QoSClass, work: @Sendable () -> Void)],
        afterWorkers: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let deadline = DispatchTime.now() + timeoutSeconds
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let ready = DispatchGroup()
            let start = DispatchSemaphore(value: 0)
            let done = DispatchGroup()
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { completed in
                let first = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: completed) }
            }
            let cleanup = DispatchGroup()
            cleanup.enter()
            let timeoutWork = DispatchWorkItem { finish(false) }
            for entry in blocks {
                ready.enter()
                done.enter()
                DispatchQueue.global(qos: entry.qos).async {
                    ready.leave()
                    start.wait()
                    entry.work()
                    done.leave()
                }
            }
            ready.notify(queue: .global(qos: .userInteractive)) {
                for _ in 0..<blocks.count { start.signal() }
            }
            done.notify(queue: .global(qos: .userInteractive)) {
                Task {
                    await afterWorkers()
                    cleanup.leave()
                }
            }
            cleanup.notify(queue: .global(qos: .userInteractive)) {
                timeoutWork.cancel()
                finish(DispatchTime.now() <= deadline)
            }
            DispatchQueue.global(qos: .userInteractive).asyncAfter(
                deadline: deadline,
                execute: timeoutWork
            )
        }
    }

    private final class OrderTestSleeper: Sendable {
        private struct State {
            var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
            var countObservers: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func sleep(_ duration: Duration) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let (cancelled, ready): (Bool, [CheckedContinuation<Void, Never>]) = state.withLock { s in
                        if Task.isCancelled {
                            return (true, [])
                        }
                        s.waiters.append((id, continuation))
                        return (false, Self.drainObserversLocked(&s))
                    }
                    if cancelled {
                        continuation.resume(throwing: CancellationError())
                    }
                    for obs in ready { obs.resume() }
                }
            } onCancel: {
                let removed: CheckedContinuation<Void, Error>? = state.withLock { s in
                    guard let idx = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return s.waiters.remove(at: idx).continuation
                }
                removed?.resume(throwing: CancellationError())
            }
        }

        func waitForWaiters(count target: Int) async {
            await withCheckedContinuation { continuation in
                let already: Bool = state.withLock { s in
                    if s.waiters.count >= target { return true }
                    s.countObservers.append((target, continuation))
                    return false
                }
                if already { continuation.resume() }
            }
        }

        func fireAllSequentially() {
            while true {
                let next: CheckedContinuation<Void, Error>? = state.withLock { s in
                    guard !s.waiters.isEmpty else { return nil }
                    return s.waiters.removeFirst().continuation
                }
                guard let next else { return }
                next.resume()
            }
        }

        private static func drainObserversLocked(_ s: inout State) -> [CheckedContinuation<Void, Never>] {
            var ready: [CheckedContinuation<Void, Never>] = []
            s.countObservers.removeAll { item in
                if s.waiters.count >= item.target {
                    ready.append(item.continuation)
                    return true
                }
                return false
            }
            return ready
        }
    }

    private static func drainUntilBudgetSentinel(
        _ iterator: inout AsyncStream<DrivePictureSessionStatus>.AsyncIterator,
        sentinelCount: Int
    ) async -> [DrivePictureSessionStatus] {
        var received: [DrivePictureSessionStatus] = []
        while let next = await iterator.next() {
            if next.readFailures.budgetExhausted == sentinelCount {
                break
            }
            received.append(next)
        }
        return received
    }

    private static func drainStreamUntilBudgetSentinel(
        _ stream: AsyncStream<DrivePictureSessionStatus>,
        sentinelCount: Int
    ) async -> [DrivePictureSessionStatus] {
        var received: [DrivePictureSessionStatus] = []
        for await next in stream {
            if next.readFailures.budgetExhausted == sentinelCount {
                break
            }
            received.append(next)
        }
        return received
    }

    @Test func concurrentStatusChangesDeliverLatestStatusLast() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-StatusOrderConcurrent-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let frameCache = DriveFrameCache(
            directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
            clock: { fixedNow }
        )
        let service = LiveDrivePictureService(
            lookup: nil,
            frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .noData, bytesRead: 0)
            },
            cachedBytesReader: nil,
            clock: { fixedNow }
        )
        await service.drainBackgroundDiskWorkForTesting()

        let stream = service.statusUpdates()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial == service.status)

        var sentinelCount = 0
        let rounds = 200
        for round in 0..<rounds {
            // Prepare a deterministic starting state for this round so both concurrent calls
            // always mutate status (`apply` also exercises the post-unlock `enqueueDiskTask` window).
            service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))
            let idA = Self.remoteIdentity(name: "round-\(round)-a.mkv")
            let idB = Self.remoteIdentity(name: "round-\(round)-b.mkv")

            await Self.runConcurrently([
                { service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: true)) },
                { service.recordRememberedFailures([idA], known: [idA: .timedOut]) },
                { service.recordRememberedFailures([idB], known: [idB: .timedOut]) }
            ])

            let expected = service.status
            sentinelCount += 1
            let sentinel = Self.remoteIdentity(name: "sentinel-\(sentinelCount).mkv")
            service.recordRememberedFailures([sentinel], known: [sentinel: .budgetExhausted])

            let received = await Self.drainUntilBudgetSentinel(&iterator, sentinelCount: sentinelCount)
            #expect(
                received.last == expected,
                "round \(round): listener ended on \(String(describing: received.last)), expected \(expected) (received \(received.count) updates)"
            )
            if received.last != expected { break }
        }

        // Also cover `endSession()` racing against a concurrent status change (`allowMeteredReadsForSession()`).
        for round in 0..<100 {
            if service.status.readFailures.budgetExhausted != 0 {
                service.resetFolderBatch()
                while let next = await iterator.next() {
                    if next.readFailures.budgetExhausted == 0 { break }
                }
            }
            let seed = Self.remoteIdentity(name: "end-seed-\(round).mkv")
            service.recordRememberedFailures([seed], known: [seed: .timedOut])

            await Self.runConcurrently([
                { service.endSession() },
                { service.allowMeteredReadsForSession() }
            ])

            let expected = service.status
            let sentinel = Self.remoteIdentity(name: "end-sentinel-\(round).mkv")
            // After `endSession()`, `budgetExhausted` is always 0 before the sentinel.
            service.recordRememberedFailures([sentinel], known: [sentinel: .budgetExhausted])

            let received = await Self.drainUntilBudgetSentinel(&iterator, sentinelCount: 1)
            #expect(
                received.last == expected,
                "endSession round \(round): listener ended on \(String(describing: received.last)), expected \(expected)"
            )
            if received.last != expected { break }
        }

        await service.drainBackgroundDiskWorkForTesting()
    }

    @Test func listenerAddedDuringStatusChangesReceivesLatestStatusLast() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-StatusOrderSubscribe-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let frameCache = DriveFrameCache(
            directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
            clock: { fixedNow }
        )
        let service = LiveDrivePictureService(
            lookup: nil,
            frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .noData, bytesRead: 0)
            },
            cachedBytesReader: nil,
            clock: { fixedNow }
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: false))
        await service.drainBackgroundDiskWorkForTesting()

        var sentinelCount = 0

        // Phase A: add a listener via `statusUpdates()` while multiple threads mutate status concurrently.
        for round in 0..<150 {
            service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false, networkMediaOpen: false))
            let idA = Self.remoteIdentity(name: "sub-multi-\(round).mkv")
            let capturedStream = OSAllocatedUnfairLock<AsyncStream<DrivePictureSessionStatus>?>(initialState: nil)

            await Self.runConcurrently([
                (.userInitiated, {
                    service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: true))
                }),
                (.userInitiated, {
                    service.recordRememberedFailures([idA], known: [idA: .timedOut])
                }),
                (.userInitiated, {
                    let stream = service.statusUpdates()
                    capturedStream.withLock { $0 = stream }
                })
            ])

            let expected = service.status
            sentinelCount += 1
            let sentinel = Self.remoteIdentity(name: "sub-multi-sentinel-\(sentinelCount).mkv")
            service.recordRememberedFailures([sentinel], known: [sentinel: .budgetExhausted])

            let stream = try #require(capturedStream.withLock { s -> AsyncStream<DrivePictureSessionStatus>? in
                let value = s
                s = nil
                return value
            })
            let received = await Self.drainStreamUntilBudgetSentinel(stream, sentinelCount: sentinelCount)
            #expect(
                received.last == expected,
                "phase A round \(round): newly added listener ended on \(String(describing: received.last)), expected \(expected) (received \(received.count) updates)"
            )
            if received.last != expected { break }
        }

        // Phase B: single writer emitting strictly increasing updates while listeners subscribe via `statusUpdates()`,
        // verifying the initial snapshot never arrives after a newer update.
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: false))
        let listenerThreads = 2
        let listenersPerThread = 2
        let totalListeners = listenerThreads * listenersPerThread
        let rounds = 80
        let maxWritesPerRound = 32
        var failureFound = false

        for round in 0..<rounds {
            let changeIDs = (0..<maxWritesPerRound).map { step in
                Self.remoteIdentity(name: "sub-change-\(round)-\(step).mkv")
            }
            let activeSubscribers = OSAllocatedUnfairLock(initialState: listenerThreads)
            let captured = OSAllocatedUnfairLock(
                initialState: [AsyncStream<DrivePictureSessionStatus>?](repeating: nil, count: totalListeners)
            )

            var blocks: [(qos: DispatchQoS.QoSClass, work: @Sendable () -> Void)] = [
                (.userInteractive, {
                    for changeID in changeIDs {
                        service.recordRememberedFailures([changeID], known: [changeID: .timedOut])
                        if activeSubscribers.withLock({ $0 }) == 0 { break }
                    }
                })
            ]
            for thread in 0..<listenerThreads {
                blocks.append((.utility, {
                    defer { activeSubscribers.withLock { $0 -= 1 } }
                    for slot in 0..<listenersPerThread {
                        let stream = service.statusUpdates()
                        captured.withLock { $0[thread * listenersPerThread + slot] = stream }
                    }
                }))
            }

            await Self.runConcurrently(blocks)

            let expected = service.status
            sentinelCount += 1
            let sentinel = Self.remoteIdentity(name: "sub-sentinel-\(sentinelCount).mkv")
            service.recordRememberedFailures([sentinel], known: [sentinel: .budgetExhausted])

            let streams = captured.withLock { list -> [AsyncStream<DrivePictureSessionStatus>] in
                let result = list.compactMap { $0 }
                list = []
                return result
            }
            #expect(streams.count == totalListeners)

            for (index, stream) in streams.enumerated() {
                let received = await Self.drainStreamUntilBudgetSentinel(stream, sentinelCount: sentinelCount)
                let monotonic = zip(received, received.dropFirst()).allSatisfy { lhs, rhs in
                    lhs.driveReadsTotal <= rhs.driveReadsTotal
                }
                #expect(
                    monotonic,
                    "phase B round \(round) listener \(index): initial status arrived out of order (totals: \(received.map(\.driveReadsTotal)))"
                )
                #expect(
                    received.last == expected,
                    "phase B round \(round) listener \(index): ended on \(String(describing: received.last)), expected \(expected) (received \(received.count) updates)"
                )
                if !monotonic || received.last != expected {
                    failureFound = true
                }
            }
            if failureFound { break }
        }

        await service.drainBackgroundDiskWorkForTesting()
    }

    @Test func remotePictureReadsPreserveReadingTransitionAndLatestStatus() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-StatusOrderRemoteReads-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let frameCache = DriveFrameCache(
            directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
            clock: { fixedNow }
        )
        let service = LiveDrivePictureService(
            lookup: nil,
            frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 256)
            },
            cachedBytesReader: nil,
            clock: { fixedNow }
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: false))
        await service.drainBackgroundDiskWorkForTesting()

        let stream = service.statusUpdates()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial == service.status)

        var sentinelCount = 0
        for round in 0..<200 {
            let req1 = Self.remoteRequest(driveID: "drive-a", name: "r\(round)-1.mkv", order: 0)
            let req2 = Self.remoteRequest(driveID: "drive-b", name: "r\(round)-2.mkv", order: 1)
            let req3 = Self.remoteRequest(driveID: "drive-c", name: "r\(round)-3.mkv", order: 2)

            let s1 = service.pictureStates(for: req1)
            let s2 = service.pictureStates(for: req2)
            let s3 = service.pictureStates(for: req3)
            for await _ in s1 {}
            for await _ in s2 {}
            for await _ in s3 {}

            let expected = service.status
            #expect(!expected.isReading)
            #expect(expected.driveReadsFinished == (round + 1) * 3 + sentinelCount)
            #expect(expected.driveReadsTotal == expected.driveReadsFinished)

            sentinelCount += 1
            let sentinel = Self.remoteIdentity(name: "read-sentinel-\(sentinelCount).mkv")
            service.recordRememberedFailures([sentinel], known: [sentinel: .budgetExhausted])

            let received = await Self.drainUntilBudgetSentinel(&iterator, sentinelCount: sentinelCount)
            let sawReading = received.contains(where: \.isReading)
            #expect(
                sawReading,
                "round \(round): expected an intermediate isReading == true status before completion"
            )
            #expect(
                received.last == expected,
                "round \(round): listener ended on \(String(describing: received.last)), expected \(expected)"
            )
            if received.last != expected { break }
        }

        await service.drainBackgroundDiskWorkForTesting()
    }

    @Test func statusStreamCancellationDuringStatusUpdatesDoesNotDeadlock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-StatusCancelDeadlock-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let frameCache = DriveFrameCache(
            directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
            clock: { fixedNow }
        )
        let service = LiveDrivePictureService(
            lookup: nil,
            frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .noData, bytesRead: 0)
            },
            cachedBytesReader: nil,
            clock: { fixedNow }
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: false))
        await service.drainBackgroundDiskWorkForTesting()

        let consumerCount = 8
        let updatesPerRound = 16
        let rounds = 150
        var froze = false

        for round in 0..<rounds {
            let ready = DispatchGroup()
            var consumers: [Task<Void, Never>] = []
            consumers.reserveCapacity(consumerCount)
            for _ in 0..<consumerCount {
                let stream = service.statusUpdates()
                ready.enter()
                consumers.append(Task {
                    var iterator = stream.makeAsyncIterator()
                    _ = await iterator.next()
                    ready.leave()
                    while await iterator.next() != nil {}
                })
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                ready.notify(queue: .global(qos: .userInteractive)) { continuation.resume() }
            }

            let changeIDs = (0..<updatesPerRound).map { step in
                Self.remoteIdentity(name: "cancel-status-\(round)-\(step).mkv")
            }
            let tasksToCancel = consumers
            let completed = await Self.runConcurrentlyWithDeadline(timeoutSeconds: 3.0, [
                (.userInteractive, {
                    for changeID in changeIDs {
                        service.recordRememberedFailures([changeID], known: [changeID: .timedOut])
                    }
                }),
                (.userInteractive, {
                    for task in tasksToCancel {
                        task.cancel()
                    }
                })
            ]) {
                for task in tasksToCancel { await task.value }
                await service.drainTerminationsForTesting()
            }

            #expect(
                completed,
                "round \(round): status update/cancel, consumer completion or termination drain exceeded 3 seconds"
            )
            if !completed {
                froze = true
                break
            }
        }

        if !froze {
            await service.drainBackgroundDiskWorkForTesting()
        }
    }

    @Test func tileStreamCancellationDuringQueueWaitExpiryDoesNotDeadlock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Flayer-TileCancelDeadlock-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let sleeper = OrderTestSleeper()
        let frameCache = DriveFrameCache(
            directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
            clock: { fixedNow }
        )
        let service = LiveDrivePictureService(
            lookup: nil,
            frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { _, _, _ in
                RemotePosterSampleResult(outcome: .none(reason: "unused", candidates: []), failure: .noData, bytesRead: 0)
            },
            cachedBytesReader: nil,
            clock: { fixedNow },
            sleep: { try await sleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false, networkMediaOpen: true))
        await service.drainBackgroundDiskWorkForTesting()

        let entriesPerRound = 8
        let subscribersPerEntry = 4
        let rounds = 60
        var froze = false

        for round in 0..<rounds {
            let ready = DispatchGroup()
            var consumers: [Task<Void, Never>] = []
            consumers.reserveCapacity(entriesPerRound * subscribersPerEntry)

            for entryIdx in 0..<entriesPerRound {
                let request = Self.remoteRequest(
                    driveID: "drive-a",
                    name: "cancel-tile-\(round)-\(entryIdx).mkv",
                    order: entryIdx
                )
                for _ in 0..<subscribersPerEntry {
                    let stream = service.pictureStates(for: request)
                    ready.enter()
                    consumers.append(Task {
                        var iterator = stream.makeAsyncIterator()
                        _ = await iterator.next()
                        ready.leave()
                        while await iterator.next() != nil {}
                    })
                }
            }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                ready.notify(queue: .global(qos: .userInteractive)) { continuation.resume() }
            }
            await sleeper.waitForWaiters(count: entriesPerRound)

            let tasksToCancel = consumers
            let completed = await Self.runConcurrentlyWithDeadline(timeoutSeconds: 3.0, [
                (.userInteractive, {
                    sleeper.fireAllSequentially()
                }),
                (.userInteractive, {
                    for task in tasksToCancel {
                        task.cancel()
                    }
                })
            ]) {
                for task in tasksToCancel { await task.value }
                service.endSession()
                await service.drainTerminationsForTesting()
            }

            #expect(
                completed,
                "round \(round): queue expiry/cancel, consumer completion, session end or termination drain exceeded 3 seconds"
            )
            if !completed {
                froze = true
                break
            }
        }

        if !froze {
            await service.drainBackgroundDiskWorkForTesting()
        }
    }
}
