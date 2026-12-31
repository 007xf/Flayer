import Foundation
import Network
import os
import Testing
@testable import Flayer

@Suite("Remote cache reader handoff, takeover, and priorities", .serialized, .timeLimit(.minutes(2)))
struct RemoteCacheHandoffPriorityTests {
    private static let kib = 1024
    private static let mib = 1024 * 1024

    // MARK: - Item 3 & M1: S1b close-before-open and open-before-close

    @Test func indexReadCloseBeforeOpenReusesHeadRunDuringGrace() async throws {
        let payload = RemoteCacheWiringTests.payload(0xA101, count: 8 * Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"s1b-cbo\"",
                                        firstByteDelay: .milliseconds(40), bytesPerSecond: 16 * Double(Self.mib))
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerHandoffS1bCBO-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "s1b-cbo", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"s1b-cbo\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open at 0 (open-ended), read 64 KiB, close.
        let headClient = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(headClient.status == 206)
        let first64K = try await headClient.readExactly(64 * Self.kib)
        #expect(first64K == payload.subdata(in: 0..<(64 * Self.kib)))
        headClient.close()

        // 2. Jump to the tail and read 256 KiB index, then close.
        let tailStart = payload.count - 256 * Self.kib
        let tailClient = try await LoopbackStreamClient.open(local, range: "bytes=\(tailStart)-\(payload.count - 1)")
        #expect(tailClient.status == 206)
        let tail = try await tailClient.readExactly(256 * Self.kib)
        #expect(tail == payload.subdata(in: tailStart..<payload.count))
        tailClient.close()

        // 3. Reopen at 64 KiB within the 2 s grace window and stream 2 MiB: head run must be reused.
        let resumeClient = try await LoopbackStreamClient.open(local, range: "bytes=\(64 * Self.kib)-")
        #expect(resumeClient.status == 206)
        let resumed = try await resumeClient.readExactly(2 * Self.mib)
        #expect(resumed == payload.subdata(in: (64 * Self.kib)..<(64 * Self.kib + 2 * Self.mib)))
        resumeClient.close()

        await cache.release(local)
        let log = drive.snapshotRequests()
        let headRequests = log.filter { $0.start == 0 }
        #expect(headRequests.count == 1, "Head run must be requested once, not twice, across the tail index read")
        #expect(log.count == 2, "Expected exactly 2 upstream requests (head + tail), got \(log.count)")
    }

    /// Documented M1 suspension byte allowance (tests:B1 / handoff:S4):
    /// 256 KiB (`RemoteCacheHTTPTransport.Body.bufferSuspendThreshold`) + one 64 KiB server chunk in flight
    /// + ~512–700 KiB macOS loopback TCP send/receive window (~0.70–0.85 MiB observed at <= 12 MiB/s vs
    /// ~2.4–6.0 MiB if M1 fails to suspend request #0 at 12 MiB/s across a 200–500 ms header hold).
    private static let suspensionByteAllowance = mib

    @Test func indexReadOpenBeforeCloseSuspendsHeadAndReusesSameConnection() async throws {
        let payload = RemoteCacheWiringTests.payload(0xA202, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"s1b-obc\"",
                                        firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
                                        holdHeadersForRequestIndices: [1], catchUpLateChunks: false)
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerHandoffS1bOBC-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "s1b-obc", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"s1b-obc\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open A at 0, read 64 KiB, and KEEP A OPEN (FFmpeg http_seek_internal order).
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(clientA.status == 206)
        #expect(try await clientA.readExactly(64 * Self.kib) == payload.subdata(in: 0..<(64 * Self.kib)))

        // 2. Open B at EOF - 256 KiB BEFORE closing A; hold B's headers at the server until A's
        //    bytesSent stops advancing (at 32 MiB/s an unsuspended run sends ~4.8 MiB in 150 ms).
        let tailStart = payload.count - 256 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(tailStart)-\(payload.count - 1)")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        await Self.waitForFlatBytesSent(on: drive, requestIndex: 0)
        drive.releaseHeaders(forRequestIndex: 1)

        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        clientA.close()

        let tail = try await clientB.readExactly(256 * Self.kib)
        #expect(tail == payload.subdata(in: tailStart..<payload.count))
        clientB.close()

        // 3. Open C at 64 KiB: must take over A's grace-suspended head run with zero second head request.
        let clientC = try await LoopbackStreamClient.open(local, range: "bytes=\(64 * Self.kib)-")
        #expect(clientC.status == 206)
        let resumed = try await clientC.readExactly(2 * Self.mib)
        #expect(resumed == payload.subdata(in: (64 * Self.kib)..<(64 * Self.kib + 2 * Self.mib)))
        clientC.close()

        await cache.release(local)
        let log = drive.snapshotRequests()
        let headRequests = log.filter { $0.start == 0 }
        #expect(headRequests.count == 1, "Open-before-close index jump must request the head exactly once")
        #expect(log.count == 2)
        // Assert from the request log that old head request stopped pulling while B's headers were held.
        let headAtB = try #require(log.first?.bytesSentAtOtherStart[1])
        let headAtBHeaders = try #require(log.first?.bytesSentAtHeaderRelease[1])
        let headAfterBBeforeC = try #require(log.first?.bytesSentBeforeTailEnd)
        #expect(headAtBHeaders - headAtB <= Self.suspensionByteAllowance,
                "Old head request sent \(headAtBHeaders - headAtB) B while B waited for headers (limit \(Self.suspensionByteAllowance))")
        #expect(headAfterBBeforeC - headAtB <= Self.suspensionByteAllowance,
                "Old head request sent \(headAfterBBeforeC - headAtB) B after B opened (limit \(Self.suspensionByteAllowance))")
    }

    // MARK: - Item 4, M1 & S15: Seek open-before-close and close-before-open

    @Test func seekOpenBeforeCloseSuspendsOldRunAtOnceAndStartsExactMidBlockTarget() async throws {
        let payload = RemoteCacheWiringTests.payload(0xB101, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"s2-obc\"",
                                        firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
                                        holdHeadersForRequestIndices: [1], catchUpLateChunks: false)
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSeekOBC-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "s2-obc", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"s2-obc\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // Open A at 0 and read 1 MiB, then keep A open while seeking to 50 % + 384 KiB (> 256 KiB past block start).
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(clientA.status == 206)
        #expect(try await clientA.readExactly(Self.mib) == payload.subdata(in: 0..<Self.mib))

        let seekOffset = 8 * Self.mib + 384 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        // tests:B1: hold B's headers at 32 MiB/s until A's bytesSent stays flat for 150 ms (an unsuspended
        // run sends ~4.8-12.8 MiB during this hold and fails deterministically).
        await Self.waitForFlatBytesSent(on: drive, requestIndex: 0)
        drive.releaseHeaders(forRequestIndex: 1)

        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        // FFmpeg closes old connection only after new connection's response headers arrive.
        clientA.close()

        let seekBytes = try await clientB.readExactly(2 * Self.mib)
        #expect(seekBytes == payload.subdata(in: seekOffset..<(seekOffset + 2 * Self.mib)))
        clientB.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2)
        #expect(log[0].start == 0)
        #expect(log[1].start == Int64(seekOffset),
                "First byte sent by server for far mid-block seek must be the exact seek offset (M4)")
        // S15 + M1 ordering assertion from the request log: old request stops while B waits and stays stopped.
        let bytesAtSeekArrival = try #require(log[0].bytesSentAtOtherStart[1])
        let bytesAtBHeaders = try #require(log[0].bytesSentAtHeaderRelease[1])
        #expect(bytesAtBHeaders - bytesAtSeekArrival <= Self.suspensionByteAllowance,
                "Old request sent \(bytesAtBHeaders - bytesAtSeekArrival) B while seek waited for headers (limit \(Self.suspensionByteAllowance))")
        let extraOldBytes = log[0].totalBytesSent - bytesAtSeekArrival
        #expect(extraOldBytes <= Self.suspensionByteAllowance,
                "Old request sent \(extraOldBytes) bytes after seek request arrived (must be <= \(Self.suspensionByteAllowance))")
        #expect(!log.dropFirst(2).contains(where: { $0.start < Int64(seekOffset) }),
                "No further request for the old position may follow a seek")
    }

    @Test func seekCloseBeforeOpenStartsExactMidBlockTargetWithNoFollowUpForOldPosition() async throws {
        let payload = RemoteCacheWiringTests.payload(0xB202, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"s2-cbo\"",
                                        firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
                                        holdHeadersForRequestIndices: [1], catchUpLateChunks: false)
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSeekCBO-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "s2-cbo", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"s2-cbo\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await clientA.readExactly(Self.mib) == payload.subdata(in: 0..<Self.mib))
        clientA.close()

        let seekOffset = 8 * Self.mib + 512 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        await Self.waitForFlatBytesSent(on: drive, requestIndex: 0)
        drive.releaseHeaders(forRequestIndex: 1)

        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        let seekBytes = try await clientB.readExactly(2 * Self.mib)
        #expect(seekBytes == payload.subdata(in: seekOffset..<(seekOffset + 2 * Self.mib)))
        clientB.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2)
        #expect(log[0].start == 0)
        #expect(log[1].start == Int64(seekOffset))
        let bytesAtSeekArrival = try #require(log[0].bytesSentAtOtherStart[1])
        let bytesAtBHeaders = try #require(log[0].bytesSentAtHeaderRelease[1])
        #expect(bytesAtBHeaders - bytesAtSeekArrival <= Self.suspensionByteAllowance)
        #expect(log[0].totalBytesSent - bytesAtSeekArrival <= Self.suspensionByteAllowance)
    }

    // MARK: - M1: Failed seek restores preempted old run

    @Test func failedSeekRestoresPreemptedOldRunOnSameUpstreamConnection() async throws {
        // 12 MiB file with seek target at 6.5 MiB: farther than S14's 4 MiB takeover ceiling from 0
        // and outside M4's 4 MiB tail alignment window so the server receives the exact target offset.
        let payload = RemoteCacheWiringTests.payload(0xB303, count: 12 * Self.mib)
        let seekTarget = 6 * Self.mib + 512 * Self.kib
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"m1-restore\"",
                                        firstByteDelay: .zero, bytesPerSecond: 24 * Double(Self.mib),
                                        failStartOffset: Int64(seekTarget),
                                        holdHeadersForRequestIndices: [1])
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFailedSeekRestore-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // handoff:B1 / handoff:F2 / tests:T5: use a virtual clock with 250 ms suspensionLimit and keep
        // failed clientB open past 250 ms BEFORE closing B and reading from A, so Rule 2c's 100 ms
        // timer and endReader(B) cannot mask a missing clearPreemption() on open()'s own 503 failure path.
        let clock = VirtualTimerClock()
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 },
                                     clock: { clock.now },
                                     suspensionLimit: .milliseconds(250),
                                     timerSleep: { try await clock.sleep(for: $0) })
        let identity = RemoteCacheIdentity.drive(id: "m1-restore", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"m1-restore\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // Open A at 0, read 64 KiB, keep A open.
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(clientA.status == 206)
        let part1 = try await clientA.readExactly(64 * Self.kib)
        #expect(part1 == payload.subdata(in: 0..<(64 * Self.kib)))

        // Open B at failing seek target (503) while A stays open; wait until A suspends, then release 503.
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekTarget)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        await Self.waitForFlatBytesSent(on: drive, requestIndex: 0, flatFor: .milliseconds(60), maxWait: .milliseconds(150))
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 503)

        // Keep clientB open past the 250 ms suspensionLimit before reading A: if open() failed to call
        // clearPreemption(by: B) on the 503 path, advancing 0.5 s expires run A and forces a 3rd request.
        await clock.advance(by: 0.5)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "open()'s 503 failure path must clear preemption immediately without waiting for clientB.close()")

        // M1 + handoff:B1: mpv restores old connection A and reads 7 MiB BEFORE clientB is closed,
        // continuing on the EXACT same upstream request #0 with no 3rd request.
        let readMore = 7 * Self.mib
        let remainder = try await clientA.readExactly(readMore)
        #expect(part1 + remainder == payload.subdata(in: 0..<(64 * Self.kib + readMore)))
        clientB.close()
        clientA.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2, "Restored connection A must reuse request 0 with no replacement request (got \(log.count))")
        #expect(log.map(\.start) == [0, Int64(seekTarget)])
        let sentAtB = try #require(log[0].bytesSentAtOtherStart[1])
        #expect(log[0].totalBytesSent > sentAtB + 2 * Self.mib,
                "Request 0 itself must resume streaming past \(sentAtB) B after B's 503 (got \(log[0].totalBytesSent) B)")
    }

    // MARK: - Item 3a (S14): Dynamic takeover distance

    @Test func takeoverDistanceFollowsMeasuredRateBoundsAndRejectsBeforeFirstHeld() async throws {
        let total = 10 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xC101, count: total)
        let url = try #require(URL(string: "https://media.invalid/s14.mkv"))

        // 1. Slow rate (40 KiB/s): 2 s = 80 KiB -> floor of 256 KiB applies.
        //    +200 KiB takes over (0 new request); +512 KiB starts a new run immediately.
        do {
            let clock = MutableClock(0)
            let wire = ControlledRateWire(payload: payload, etag: "\"s14-slow\"", clock: clock)
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerS14Slow-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"s14-slow\""))
            let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { clock.now },
                                             transport: RemoteCacheHTTPTransport { try await wire.send($0) })
            let upstream = RemoteCacheUpstream(url: url)

            let r1 = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            // Deliver 40 KiB over 1.0 s -> measured rate = 40 KiB/s -> takeoverLimit = 256 KiB.
            await wire.push(index: 0, count: 40 * Self.kib, advanceClockTo: 1.0)
            _ = try await fetcher.read(r1)
            await fetcher.endReader(r1)

            // Reader at +200 KiB ahead of position (40 KiB + 200 KiB = 240 KiB) must take over run 0.
            let nearOffset = Int64(240 * Self.kib)
            let rNear = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(rNear, method: "GET", rangeHeader: "bytes=\(nearOffset)-",
                                       range: nearOffset..<Int64(total))
            #expect(await wire.starts() == [0], "Within 256 KiB floor must take over the existing run")
            await fetcher.endReader(rNear)

            // Reader at +512 KiB ahead of position (40 KiB + 512 KiB = 552 KiB) must start a new run at once.
            let farOffset = Int64(552 * Self.kib)
            let rFar = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(rFar, method: "GET", rangeHeader: "bytes=\(farOffset)-",
                                       range: farOffset..<Int64(total))
            #expect(await wire.starts() == [0, farOffset],
                    "Beyond 256 KiB at 40 KiB/s must start a new run immediately instead of waiting")
            await fetcher.endReader(rFar)
            await fetcher.unregister()
        }

        // 2. Fast rate (2 MiB/s): 2 s = 4 MiB cap.
        //    +3 MiB takes over (0 new request); +5 MiB starts a new run immediately.
        //    Also verify offset < firstHeld starts a new run immediately.
        do {
            let clock = MutableClock(0)
            let wire = ControlledRateWire(payload: payload, etag: "\"s14-fast\"", clock: clock)
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("FlayerS14Fast-\(UUID())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = RemoteByteStore(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                        minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                        freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: Int64(total), validator: .etag("\"s14-fast\""))
            let fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { clock.now },
                                             transport: RemoteCacheHTTPTransport { try await wire.send($0) })
            let upstream = RemoteCacheUpstream(url: url)

            let r1 = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
            // Deliver 2 MiB over 1.0 s -> measured rate = 2 MiB/s -> takeoverLimit = 4 MiB.
            await wire.push(index: 0, count: Self.mib, advanceClockTo: 0.5)
            await wire.push(index: 0, count: Self.mib, advanceClockTo: 1.0)
            // Consume block 0 (1 MiB) so run 0 evicts block 0 and advances firstHeld to 1 MiB.
            var consumed = 0
            while consumed < Self.mib {
                let chunk = try #require(try await fetcher.read(r1))
                consumed += chunk.count
            }
            await fetcher.endReader(r1)

            // Offset 0 < firstHeld (1 MiB): must NOT take over run 0; must start a new run at 0.
            let rBehind = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(rBehind, method: "GET", rangeHeader: "bytes=0-1023", range: 0..<1024)
            #expect(await wire.starts() == [0, 0], "Offset before firstHeld must start a new run")
            await fetcher.endReader(rBehind)

            // Offset 5 MiB is +3 MiB ahead of run 0's position (2 MiB) -> within 4 MiB cap -> takes over run 0!
            let rWithinCap = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(rWithinCap, method: "GET", rangeHeader: "bytes=\(5 * Self.mib)-",
                                       range: Int64(5 * Self.mib)..<Int64(total))
            #expect(await wire.starts() == [0, 0], "+3 MiB at 2 MiB/s must take over run 0 without a new request")
            await fetcher.endReader(rWithinCap)

            // Offset 7 MiB is +5 MiB ahead of run 0's position (2 MiB) -> exceeds 4 MiB cap -> starts a new run!
            let rBeyondCap = await fetcher.beginReader(upstream: upstream, priority: .player, persistent: false)
            _ = try await fetcher.open(rBeyondCap, method: "GET", rangeHeader: "bytes=\(7 * Self.mib)-",
                                       range: Int64(7 * Self.mib)..<Int64(total))
            #expect(await wire.starts() == [0, 0, Int64(7 * Self.mib)],
                    "+5 MiB exceeds the 4 MiB takeover ceiling and must start a new run immediately")
            await fetcher.endReader(rBeyondCap)
            await fetcher.unregister()
        }
    }

    // MARK: - Item 5 & M6: Seek with transcription relay + grace run, sidecar fairness, eviction order

    @Test func seekWithActiveTranscriptionRelayAndGraceRunDispatchesPlayerBeforeBackground() async throws {
        let payload = RemoteCacheWiringTests.payload(0xD101, count: 12 * Self.mib)
        let host = GatedStreamingHost(files: ["/movie.mkv": payload], etags: ["/movie.mkv": "\"m6a\""])
        defer { host.stop() }
        let base = try await host.start()
        let url = base.appendingPathComponent("movie.mkv")
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM6SeekRelay-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let scheduler = try #require(cache.hostScheduler)
        let identity = RemoteCacheIdentity.drive(id: "m6a", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"m6a\""))
        let playerLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: RemoteCacheOptions(cacheOnly: false, priority: .player, persistent: false),
            contentType: "video/x-matroska"
        )))
        let relayLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: RemoteCacheOptions(cacheOnly: false, priority: .background, persistent: false),
            contentType: "video/x-matroska"
        )))

        var arrivals = host.arrivals.makeAsyncIterator()

        // 1. Player opens at 0, receives first chunk, then closes so a grace run exists on the host
        //    (1 host permit held; player remains registered during the 2 s grace).
        host.setGateHeaders(false)
        host.setGateBodyAfterFirstChunk(true)
        let headClient = try await LoopbackStreamClient.open(playerLocal, range: "bytes=0-")
        let headArrival = try #require(await arrivals.next())
        #expect(headArrival.range == "bytes=0-")
        _ = try await headClient.readExactly(64 * Self.kib)
        headClient.close()

        // 2. Transcription relay opens on the same file and gets its first 4 MiB chunk in flight
        //    (occupying the 1 allowed background slot while player is registered).
        let relayTask = Task<Data, Error> {
            let client = try await LoopbackStreamClient.open(relayLocal, range: "bytes=0-")
            defer { client.close() }
            return try await client.readExactly(8 * Self.mib)
        }
        let relayChunk1 = try #require(await arrivals.next())
        #expect(relayChunk1.range == "bytes=0-\(4 * Self.mib - 1)",
                "Background transcription relay must cap each request at 4 MiB (M6)")

        // 3. tests:S3 (#1): eliminate any hop-count race by forcing relayChunk2 to park in the
        //    scheduler's backgroundWaiters queue BEFORE the player seek even starts!
        let bgHoldTask = Task { try await scheduler.acquire(host: origin, priority: .background) }
        try await Self.waitUntil { scheduler.waiterCount(for: origin) == 1 }
        host.releaseBody(relayChunk1.id)
        let bgHoldPermit = try await bgHoldTask.value
        defer { bgHoldPermit.release() }
        // relayChunk1 finished -> bgHoldPermit now owns the sole background slot -> relayChunk2 parks FIRST.
        try await Self.waitUntil { scheduler.waiterCount(for: origin) == 1 }

        // 4. Gate new headers at the server and start the player seek to 6 MiB. Even though relayChunk2
        //    was queued first, the player seek must be granted its permit and reach the server BEFORE relayChunk2.
        host.setGateHeaders(true)
        let seekOffset = 6 * Self.mib
        let seekTask = Task<Data, Error> {
            let client = try await LoopbackStreamClient.open(playerLocal, range: "bytes=\(seekOffset)-")
            defer { client.close() }
            return try await client.readExactly(Self.mib)
        }
        let nextArrival = try #require(await arrivals.next())
        #expect(nextArrival.range == "bytes=\(seekOffset)-",
                "Player's seek request must be dispatched before already-queued background relay chunk 2")
        #expect(scheduler.isWaitingForPlayerFirstByte(for: origin),
                "M6 first-byte gate must be active while player seek waits for headers")

        // 5. Release bgHoldPermit WHILE the seek's headers are still held: a connection slot and the
        //    background slot are now BOTH free, yet M6's waitingForFirstByte gate must STILL keep
        //    relayChunk2 parked until the player seek gets its first byte!
        bgHoldPermit.release()
        try await Task.sleep(for: .milliseconds(40))
        #expect(scheduler.waiterCount(for: origin) == 1,
                "Queued background relay chunk 2 must stay blocked while player awaits its first byte")
        #expect(!host.arrivedRanges.contains("bytes=\(4 * Self.mib)-\(8 * Self.mib - 1)"),
                "No background request may dispatch to the server before the player seek receives its first byte")

        // 6. Release seek headers -> seek gets first byte -> relayChunk2 now dispatches and completes.
        host.setGateHeaders(false)
        host.setGateBodyAfterFirstChunk(false)
        host.releaseAll()
        let relayChunk2Arrival = try #require(await arrivals.next())
        #expect(relayChunk2Arrival.range == "bytes=\(4 * Self.mib)-\(8 * Self.mib - 1)")
        #expect(!host.arrivedRanges.contains { $0.hasPrefix("bytes=\(64 * Self.kib)-") },
                "Relay's first 4 MiB request must complete without a retry from byte 65536")
        #expect(try await seekTask.value == payload.subdata(in: seekOffset..<(seekOffset + Self.mib)))
        #expect(try await relayTask.value == payload.subdata(in: 0..<(8 * Self.mib)))
        await cache.release(playerLocal)
        await cache.release(relayLocal)
    }

    @Test func sidecarListingQueuedDuringPlaybackWithActiveRelayIsServedWithinOneBackgroundChunk() async throws {
        let payload = RemoteCacheWiringTests.payload(0xD202, count: 12 * Self.mib)
        let host = GatedStreamingHost(files: ["/movie.mkv": payload], etags: ["/movie.mkv": "\"m6b\""])
        defer { host.stop() }
        let base = try await host.start()
        let url = base.appendingPathComponent("movie.mkv")
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM6Sidecar-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let scheduler = try #require(cache.hostScheduler)
        let identity = RemoteCacheIdentity.drive(id: "m6b", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"m6b\""))
        let playerLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: RemoteCacheOptions(cacheOnly: false, priority: .player, persistent: false),
            contentType: "video/x-matroska"
        )))
        let relayLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: RemoteCacheOptions(cacheOnly: false, priority: .background, persistent: false),
            contentType: "video/x-matroska"
        )))

        var arrivals = host.arrivals.makeAsyncIterator()

        // 1. Player opens and receives its first bytes so it is active on `origin` (backgroundLimitWithPlayer == 1).
        host.setGateHeaders(false)
        host.setGateBodyAfterFirstChunk(true)
        let playerClient = try await LoopbackStreamClient.open(playerLocal, range: "bytes=0-")
        let playerArrival = try #require(await arrivals.next())
        #expect(playerArrival.range == "bytes=0-")
        _ = try await playerClient.readExactly(64 * Self.kib)

        // 2. Transcription relay starts reading the 12 MiB file; its first request is capped at 4 MiB.
        let relayTask = Task<Data, Error> {
            let client = try await LoopbackStreamClient.open(relayLocal, range: "bytes=0-")
            defer { client.close() }
            return try await client.readExactly(8 * Self.mib)
        }
        let relayChunk1 = try #require(await arrivals.next())
        #expect(relayChunk1.range == "bytes=0-\(4 * Self.mib - 1)")

        // 3. Queue a sidecar listing request at background priority while the relay's first 4 MiB request is in flight.
        let sidecarEvent = OSAllocatedUnfairLock(initialState: false)
        let sidecarTask = Task<RemoteCacheHostScheduler.Permit, Error> {
            let permit = try await scheduler.acquire(host: origin, priority: .background)
            sidecarEvent.withLock { $0 = true }
            return permit
        }
        try await Self.waitUntil { scheduler.waiterCount(for: origin) == 1 }

        // 4. Finish the relay's first 4 MiB request: the sidecar listing must receive the permit BEFORE
        //    the relay's second 4 MiB request is dispatched to the host!
        host.releaseBody(relayChunk1.id)
        let sidecarPermit = try await sidecarTask.value
        #expect(sidecarEvent.withLock { $0 })
        #expect(host.arrivedRanges.filter { $0.hasPrefix("bytes=\(4 * Self.mib)-") }.isEmpty,
                "Sidecar listing must be served before the relay starts its second 4 MiB request")

        // Release sidecar permit and let the relay finish its second 4 MiB chunk cleanly.
        sidecarPermit.release()
        let relayChunk2 = try #require(await arrivals.next())
        #expect(relayChunk2.range == "bytes=\(4 * Self.mib)-\(8 * Self.mib - 1)")
        #expect(!host.arrivedRanges.contains { $0.hasPrefix("bytes=\(64 * Self.kib)-") },
                "Relay's first 4 MiB request must complete without a retry from byte 65536")
        host.setGateBodyAfterFirstChunk(false)
        host.releaseAll()
        #expect(try await relayTask.value == payload.subdata(in: 0..<(8 * Self.mib)))

        playerClient.close()
        await cache.release(playerLocal)
        await cache.release(relayLocal)
    }

    private enum HookWaitEvent: Sendable, Equatable, CustomStringConvertible {
        case reachedHook
        case clientEnded(String)

        var description: String {
            switch self {
            case .reachedHook: "reachedHook"
            case .clientEnded(let reason): "clientEnded(\(reason))"
            }
        }
    }

    @Test func gatedStreamingHostDoesNotPublishArrivalBeforeHeldBodyIsRegistered() async throws {
        let payload = RemoteCacheWiringTests.payload(0xD203, count: 256 * Self.kib)
        let hookEvents = AsyncStream<HookWaitEvent>.makeStream()
        defer { hookEvents.continuation.finish() }
        let allowRegister = DispatchSemaphore(value: 0)
        let unblocked = OSAllocatedUnfairLock(initialState: false)
        let unblockRegister: @Sendable () -> Void = {
            if unblocked.withLock({ let was = $0; $0 = true; return !was }) {
                allowRegister.signal()
            }
        }
        let targetRange = "bytes=0-\(payload.count - 1)"
        let host = GatedStreamingHost(
            files: ["/movie.mkv": payload],
            etags: ["/movie.mkv": "\"gate-order-a\""],
            beforeRegisterHeldBody: { arrival in
                guard arrival.range == targetRange else { return }
                hookEvents.continuation.yield(.reachedHook)
                allowRegister.wait()
            }
        )
        defer { host.stop() }
        defer { unblockRegister() }
        let base = try await host.start()
        let url = base.appendingPathComponent("movie.mkv")

        var arrivals = host.arrivals.makeAsyncIterator()
        var hookIter = hookEvents.stream.makeAsyncIterator()
        host.setGateHeaders(false)
        host.setGateBodyAfterFirstChunk(true)

        let clientTask = Task<Void, Never> {
            defer { hookEvents.continuation.finish() }
            do {
                let client = try await LoopbackStreamClient.open(url, range: targetRange)
                defer { client.close() }
                _ = try await client.readExactly(payload.count)
                hookEvents.continuation.yield(.clientEnded("client read full body without reaching beforeRegisterHeldBody"))
            } catch {
                hookEvents.continuation.yield(.clientEnded("client failed before reaching beforeRegisterHeldBody: \(error)"))
            }
        }
        defer { clientTask.cancel() }

        let hookEvent = try #require(await hookIter.next(),
                                     "Hook event stream ended before host reached beforeRegisterHeldBody")
        try #require(hookEvent == .reachedHook, "Host did not reach beforeRegisterHeldBody: \(hookEvent)")
        #expect(host.arrivedRanges == [targetRange],
                "rangesLog must still record arrivals before heldBodies[id] registration")

        // Close arrivalStream while handle is still blocked before registering heldBodies[id].
        host.stop()
        let earlyArrival = await arrivals.next()
        #expect(earlyArrival == nil, "No arrival may be published before heldBodies[id] is registered")

        unblockRegister()
        clientTask.cancel()
        await clientTask.value
    }

    @Test func gatedStreamingHostSendsFirstChunkBeforeRegistrationAndImmediateReleaseDeliversFullBody() async throws {
        let payload = RemoteCacheWiringTests.payload(0xD204, count: 256 * Self.kib)
        let hookEvents = AsyncStream<HookWaitEvent>.makeStream()
        defer { hookEvents.continuation.finish() }
        let firstChunkStream = AsyncStream<Result<(Int, Data), Error>>.makeStream()
        defer { firstChunkStream.continuation.finish() }
        let allowRegister = DispatchSemaphore(value: 0)
        let unblocked = OSAllocatedUnfairLock(initialState: false)
        let unblockRegister: @Sendable () -> Void = {
            if unblocked.withLock({ let was = $0; $0 = true; return !was }) {
                allowRegister.signal()
            }
        }
        let targetRange = "bytes=0-\(payload.count - 1)"
        let host = GatedStreamingHost(
            files: ["/movie.mkv": payload],
            etags: ["/movie.mkv": "\"gate-order-b1\""],
            beforeRegisterHeldBody: { arrival in
                guard arrival.range == targetRange else { return }
                hookEvents.continuation.yield(.reachedHook)
                allowRegister.wait()
            }
        )
        defer { host.stop() }
        defer { unblockRegister() }
        let base = try await host.start()
        let url = base.appendingPathComponent("movie.mkv")

        var arrivals = host.arrivals.makeAsyncIterator()
        var hookIter = hookEvents.stream.makeAsyncIterator()
        var firstChunkIter = firstChunkStream.stream.makeAsyncIterator()
        host.setGateHeaders(false)
        host.setGateBodyAfterFirstChunk(true)

        let clientTask = Task<Data, Error> {
            defer {
                firstChunkStream.continuation.finish()
                hookEvents.continuation.finish()
            }
            do {
                let client = try await LoopbackStreamClient.open(url, range: targetRange)
                defer { client.close() }
                let first = try await client.readExactly(64 * Self.kib)
                firstChunkStream.continuation.yield(.success((client.status, first)))
                let remainder = try await client.readExactly(payload.count - 64 * Self.kib)
                hookEvents.continuation.yield(.clientEnded("client read full body without reaching beforeRegisterHeldBody"))
                return remainder
            } catch {
                firstChunkStream.continuation.yield(.failure(error))
                hookEvents.continuation.yield(.clientEnded("client failed before reaching beforeRegisterHeldBody: \(error)"))
                throw error
            }
        }
        defer { clientTask.cancel() }

        // Host is paused right before registering heldBodies[id]; head + first 64 KiB must already be on the wire.
        let hookEvent = try #require(await hookIter.next(),
                                     "Hook event stream ended before host reached beforeRegisterHeldBody")
        try #require(hookEvent == .reachedHook, "Host did not reach beforeRegisterHeldBody: \(hookEvent)")

        let firstChunkResult = try #require(
            await firstChunkIter.next(),
            "Client ended before delivering the first 64 KiB while host was blocked at beforeRegisterHeldBody"
        )
        let (status, first64K) = try firstChunkResult.get()
        #expect(status == 206)
        #expect(first64K == payload.subdata(in: 0..<(64 * Self.kib)))

        // Allow registration + arrival publication, then immediately release the body.
        unblockRegister()
        let arrival = try #require(await arrivals.next())
        #expect(arrival.range == targetRange)
        host.releaseBody(arrival.id)

        let remainder = try await clientTask.value
        #expect(first64K + remainder == payload)
    }

    @Test func permitEvictionOrderAndUnregisterCancelsGraceImmediately() async throws {
        // Part 1: Deterministic unit test of M6 permit eviction order on RemoteCacheHostScheduler:
        // .background -> .suspendedOrphanRun -> .suspendedOwnedRun; .activePlayer is never evicted.
        let scheduler = RemoteCacheHostScheduler()
        let origin = "http://127.0.0.1:49001"
        let evicted = OSAllocatedUnfairLock(initialState: [String]())

        let ownedPermit = try await scheduler.acquire(host: origin, priority: .player, preemptionKind: .suspendedOwnedRun)
        ownedPermit.updatePreemption(.suspendedOwnedRun) {
            evicted.withLock { $0.append("suspendedOwnedRun") }
            ownedPermit.release()
        }
        let orphanPermit = try await scheduler.acquire(host: origin, priority: .player, preemptionKind: .suspendedOrphanRun)
        orphanPermit.updatePreemption(.suspendedOrphanRun) {
            evicted.withLock { $0.append("suspendedOrphanRun") }
            orphanPermit.release()
        }
        let bgPermit = try await scheduler.acquire(host: origin, priority: .background, preemptionKind: .background)
        bgPermit.updatePreemption(.background) {
            evicted.withLock { $0.append("background") }
            bgPermit.release()
        }

        let p1 = try await scheduler.acquire(host: origin, priority: .player)
        let p2 = try await scheduler.acquire(host: origin, priority: .player)
        let p3 = try await scheduler.acquire(host: origin, priority: .player)
        #expect(evicted.withLock { $0 } == ["background", "suspendedOrphanRun", "suspendedOwnedRun"])

        // With all 3 slots held by .activePlayer, a 4th player waiter must wait rather than evict.
        let p4Task = Task { try await scheduler.acquire(host: origin, priority: .player) }
        try await Self.waitUntil { scheduler.waiterCount(for: origin) == 1 }
        p1.release()
        let p4 = try await p4Task.value
        p2.release(); p3.release(); p4.release()

        // Part 2: Live loopback test — when 3 background runs hold all 3 slots, a player preempts 1 background
        // run immediately (which then cleanly retries from its offset), and unregister cancels grace immediately.
        let payload = RemoteCacheWiringTests.payload(0xE101, count: 4 * Self.mib)
        let host = GatedStreamingHost(files: ["/file.mkv": payload], etags: ["/file.mkv": "\"m6-evict\""])
        defer { host.stop() }
        let base = try await host.start()
        let url = base.appendingPathComponent("file.mkv")
        let hostOrigin = try #require(RemoteCacheHostScheduler.originKey(for: url))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerM6EvictLive-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(root: root, capacity: 16 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 })
        let liveScheduler = try #require(cache.hostScheduler)
        let identity = RemoteCacheIdentity.drive(id: "m6-evict", path: "/file.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"m6-evict\""))
        let bgLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: RemoteCacheOptions(cacheOnly: false, priority: .background, persistent: false),
            contentType: "video/x-matroska"
        )))
        let playerLocal = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: RemoteCacheOptions(cacheOnly: false, priority: .player, persistent: false),
            contentType: "video/x-matroska"
        )))

        var arrivals = host.arrivals.makeAsyncIterator()
        host.setGateHeaders(false)
        host.setGateBodyAfterFirstChunk(true)

        // Fill all 3 host connections with 3 concurrent background reads at distinct non-overlapping ranges.
        let bgTask1 = Task { try await Self.fetchRange(bgLocal, range: "bytes=0-1048575", expectedCount: Self.mib) }
        let bgTask2 = Task { try await Self.fetchRange(bgLocal, range: "bytes=1048576-2097151", expectedCount: Self.mib) }
        let bgTask3 = Task { try await Self.fetchRange(bgLocal, range: "bytes=2097152-3145727", expectedCount: Self.mib) }
        _ = try #require(await arrivals.next())
        _ = try #require(await arrivals.next())
        _ = try #require(await arrivals.next())

        // Player arrives while all 3 slots are held by background runs: must preempt one background run at once!
        let playerClient = try await LoopbackStreamClient.open(playerLocal, range: "bytes=\(3 * Self.mib)-")
        let playerArrival = try #require(await arrivals.next())
        #expect(playerArrival.range == "bytes=\(3 * Self.mib)-")
        #expect(try await playerClient.readExactly(64 * Self.kib) == payload.subdata(in: (3 * Self.mib)..<(3 * Self.mib + 64 * Self.kib)))

        // Close playerClient -> enters 2 s grace (player still registered on origin).
        playerClient.close()
        try await Self.waitUntil { liveScheduler.hasActivePlayer(for: hostOrigin) }

        // Release playerLocal (unregister) -> cancels grace run AND player grace token immediately!
        await cache.release(playerLocal)
        #expect(!liveScheduler.hasActivePlayer(for: hostOrigin),
                "Unregistering the route must cancel grace runs and player priority immediately")

        // Release remaining gated bodies: all 3 background reads (including the preempted one!) finish byte-exact.
        host.setGateBodyAfterFirstChunk(false)
        host.releaseAll()
        #expect(try await bgTask1.value == payload.subdata(in: 0..<Self.mib))
        #expect(try await bgTask2.value == payload.subdata(in: Self.mib..<(2 * Self.mib)))
        #expect(try await bgTask3.value == payload.subdata(in: (2 * Self.mib)..<(3 * Self.mib)))
        await cache.release(bgLocal)
    }

    // MARK: - Fix Round 1 Item 2: Slow first byte (25 s and 45 s) in both orders, reader resume, cached stretch

    @Test(arguments: [25.0, 45.0])
    func indexReadOpenBeforeCloseSurvivesSlowFirstByteWithInjectedTimer(delaySeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xE101, count: 8 * Self.mib)
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"slow-s1b-obc\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            holdHeadersForRequestIndices: [1], catchUpLateChunks: false
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSlowS1bOBC-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Production 20 s suspension limit & 2 s grace duration driven by injected virtual timers.
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "slow-s1b-obc-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"slow-s1b-obc\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open head A at 0, read 64 KiB, keep A open (open-before-close).
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(clientA.status == 206)
        #expect(try await clientA.readExactly(64 * Self.kib) == payload.subdata(in: 0..<(64 * Self.kib)))

        // 2. Open tail B while A stays open; B's headers are held for delaySeconds (25 s / 45 s).
        let tailStart = payload.count - 256 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(tailStart)-\(payload.count - 1)")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)

        // Advance virtual time across both 2 s grace and 20 s suspension limit up to delaySeconds.
        await clock.advance(by: 5)
        await clock.advance(by: 16)
        await clock.advance(by: delaySeconds - 21)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Rule 2a: head run must NOT expire during a \(Int(delaySeconds)) s first-byte wait")

        // 3. Release B's headers at t = delaySeconds; close A once B's headers arrive, read index, close B.
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        clientA.close()
        let tail = try await clientB.readExactly(256 * Self.kib)
        #expect(tail == payload.subdata(in: tailStart..<payload.count))
        clientB.close()

        // 4. Advance 0.5 s (< 2 s grace after B's first byte) and reopen head C at 64 KiB -> reuses head run!
        await clock.advance(by: 0.5)
        let clientC = try await LoopbackStreamClient.open(local, range: "bytes=\(64 * Self.kib)-")
        #expect(clientC.status == 206)
        let resumed = try await clientC.readExactly(2 * Self.mib)
        #expect(resumed == payload.subdata(in: (64 * Self.kib)..<(64 * Self.kib + 2 * Self.mib)))
        clientC.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2, "Head must be requested once across \(Int(delaySeconds)) s OBC index read (got \(log.count))")
        #expect(log.filter { $0.start == 0 }.count == 1)
        let sentAtB = try #require(log[0].bytesSentAtOtherStart[1])
        let sentAtBHeaders = try #require(log[0].bytesSentAtHeaderRelease[1])
        #expect(sentAtBHeaders - sentAtB <= Self.mib,
                "Old head run sent \(sentAtBHeaders - sentAtB) B during \(Int(delaySeconds)) s OBC wait (limit 1 MiB)")
    }

    @Test(arguments: [25.0, 45.0])
    func indexReadCloseBeforeOpenSurvivesSlowFirstByteWithInjectedTimer(delaySeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xE202, count: 8 * Self.mib)
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"slow-s1b-cbo\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            holdHeadersForRequestIndices: [1], catchUpLateChunks: false
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSlowS1bCBO-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "slow-s1b-cbo-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"slow-s1b-cbo\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open head A at 0, read 64 KiB, CLOSE A first (close-before-open!).
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(clientA.status == 206)
        #expect(try await clientA.readExactly(64 * Self.kib) == payload.subdata(in: 0..<(64 * Self.kib)))
        clientA.close()

        // 2. Open tail B within grace; B's headers are held for delaySeconds (25 s / 45 s).
        let tailStart = payload.count - 256 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(tailStart)-\(payload.count - 1)")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)

        // Advance virtual time well past both 2 s grace and 20 s suspension limit while B awaits first byte.
        await clock.advance(by: 3)
        await clock.advance(by: 18)
        await clock.advance(by: delaySeconds - 21)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Rule 2b: orphan grace run must NOT expire during a \(Int(delaySeconds)) s first-byte wait")

        // 3. Release B's headers at t = delaySeconds; read index and close B.
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        let tail = try await clientB.readExactly(256 * Self.kib)
        #expect(tail == payload.subdata(in: tailStart..<payload.count))
        clientB.close()

        // 4. Reopen head C within 2 s after B got its first byte -> reuses original head run!
        await clock.advance(by: 0.5)
        let clientC = try await LoopbackStreamClient.open(local, range: "bytes=\(64 * Self.kib)-")
        #expect(clientC.status == 206)
        let resumed = try await clientC.readExactly(2 * Self.mib)
        #expect(resumed == payload.subdata(in: (64 * Self.kib)..<(64 * Self.kib + 2 * Self.mib)))
        clientC.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2, "Head must be requested once across \(Int(delaySeconds)) s CBO index read (got \(log.count))")
        #expect(log.filter { $0.start == 0 }.count == 1)
        let sentAtB = try #require(log[0].bytesSentAtOtherStart[1])
        let sentAtBHeaders = try #require(log[0].bytesSentAtHeaderRelease[1])
        #expect(sentAtBHeaders - sentAtB <= Self.mib,
                "Old head run sent \(sentAtBHeaders - sentAtB) B during \(Int(delaySeconds)) s CBO wait (limit 1 MiB)")
    }

    @Test(arguments: [25.0, 45.0], [false, true])
    func seekOpenBeforeCloseSuspendsOldRunAcrossSlowFirstByteThenExpiresAfterGrace(delaySeconds: Double, lateChunk: Bool) async throws {
        let payload = RemoteCacheWiringTests.payload(0xE303, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"slow-s2-obc\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            holdHeadersForRequestIndices: [1], catchUpLateChunks: false,
            chunkLateness: { lateChunk && $0 == 8 ? 0.12 : 0 }
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSlowS2OBC-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "slow-s2-obc-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"slow-s2-obc\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open A at 0, read 1 MiB, keep A open (OBC).
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await clientA.readExactly(Self.mib) == payload.subdata(in: 0..<Self.mib))

        // 2. Open B at 50 % + 384 KiB while A stays open; hold B's headers for delaySeconds.
        let seekOffset = 8 * Self.mib + 384 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        // Let any timer tasks scheduled at B's arrival enter `clock.sleep` before advancing the virtual clock.
        try await Task.sleep(for: .milliseconds(30))
        await clock.advance(by: delaySeconds)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!drive.isClosed(requestIndex: 0),
                "Old head run stays suspended (not expired) while B waits \(Int(delaySeconds)) s for first byte")

        // 3. Release B's headers, close A, stream 2 MiB from B.
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        clientA.close()
        #expect(try await clientB.readExactly(2 * Self.mib) == payload.subdata(in: seekOffset..<(seekOffset + 2 * Self.mib)))

        // 4. tests:T4: wait specifically for A's 2 s grace timer (and for A's 20 s suspension timer to
        //    be cleared after clientA.close() is processed), never matching an arbitrary pending timer.
        try await Self.waitUntil { !clock.hasPending(duration: 20.0) && clock.pendingCount(duration: 2.0) >= 2 }
        await clock.advance(by: 1.5)
        try await Task.sleep(for: .milliseconds(15))
        #expect(!drive.isClosed(requestIndex: 0), "Old run must stay alive inside 2 s grace")
        await clock.advance(by: 1.0)
        try await drive.waitUntilClosed(requestIndex: 0)

        clientB.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2)
        #expect(log[0].start == 0)
        #expect(log[1].start == Int64(seekOffset))
        let sentAtSeek = try #require(log[0].bytesSentAtOtherStart[1])
        #expect(log[0].totalBytesSent - sentAtSeek <= Self.mib,
                "Old position sent \(log[0].totalBytesSent - sentAtSeek) B after seek arrived (limit 1 MiB)")
    }

    @Test(arguments: [25.0, 45.0])
    func seekCloseBeforeOpenPausesGraceAcrossSlowFirstByteThenExpiresAfterGrace(delaySeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xE404, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"slow-s2-cbo\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            holdHeadersForRequestIndices: [1], catchUpLateChunks: false
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerSlowS2CBO-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "slow-s2-cbo-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"slow-s2-cbo\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open A at 0, read 1 MiB, close A (close-before-open).
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await clientA.readExactly(Self.mib) == payload.subdata(in: 0..<Self.mib))
        clientA.close()

        // 2. Open B at 50 % + 512 KiB; hold B's headers for delaySeconds.
        let seekOffset = 8 * Self.mib + 512 * Self.kib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        // Let any timer tasks scheduled at B's arrival enter `clock.sleep` before advancing the virtual clock.
        try await Task.sleep(for: .milliseconds(30))
        await clock.advance(by: delaySeconds)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!drive.isClosed(requestIndex: 0),
                "Rule 2b: orphan head run stays alive while B waits \(Int(delaySeconds)) s for first byte")

        // 3. Release B's headers, stream 2 MiB from B, then verify A expires 2 s after B's first byte.
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        #expect(try await clientB.readExactly(2 * Self.mib) == payload.subdata(in: seekOffset..<(seekOffset + 2 * Self.mib)))

        // tests:T4: wait specifically for A's 2 s grace timer before advancing the virtual clock.
        try await Self.waitUntil { clock.hasPending(duration: 2.0) }
        await clock.advance(by: 1.5)
        try await Task.sleep(for: .milliseconds(15))
        #expect(!drive.isClosed(requestIndex: 0), "Old run must not expire before 2 s after B's first byte")
        await clock.advance(by: 1.0)
        try await drive.waitUntilClosed(requestIndex: 0)

        clientB.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2)
        #expect(log[0].start == 0)
        #expect(log[1].start == Int64(seekOffset))
        let sentAtSeek = try #require(log[0].bytesSentAtOtherStart[1])
        #expect(log[0].totalBytesSent - sentAtSeek <= Self.mib)
    }

    @Test func twoConcurrentPlayerReadersOnOneFileBothPlayWithoutStalling() async throws {
        let payload = RemoteCacheWiringTests.payload(0xE505, count: 14 * Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"two-windows\"",
                                        firstByteDelay: .milliseconds(20), bytesPerSecond: 32 * Double(Self.mib))
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerTwoWindows-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Default 20 s suspension limit; both windows must play simultaneously without any 20 s stall.
        let cache = RemoteMediaCache(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                     minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                     freeSpace: { _ in 1 << 30 }, suspensionLimit: .seconds(20))
        let identity = RemoteCacheIdentity.drive(id: "two-windows", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"two-windows\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: .init(persistent: false), contentType: "video/x-matroska"
        )))

        // Window 1 opens at 0 and reads 256 KiB; Window 2 opens at 7 MiB (far away -> initially preempts Window 1).
        let win1 = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        let w1Part1 = try await win1.readExactly(256 * Self.kib)
        #expect(w1Part1 == payload.subdata(in: 0..<(256 * Self.kib)))

        let win2Offset = 7 * Self.mib
        let win2 = try await LoopbackStreamClient.open(local, range: "bytes=\(win2Offset)-")
        let w2Part1 = try await win2.readExactly(256 * Self.kib)
        #expect(w2Part1 == payload.subdata(in: win2Offset..<(win2Offset + 256 * Self.kib)))

        // Rule 2c: both windows keep reading concurrently -> Window 1 resumes its original run immediately!
        let started = ContinuousClock.now
        async let w1Rest = win1.readExactly(3 * Self.mib)
        async let w2Rest = win2.readExactly(3 * Self.mib)
        let (r1, r2) = try await (w1Rest, w2Rest)
        let elapsed = ContinuousClock.now - started
        win1.close()
        win2.close()
        await cache.release(local)

        #expect(w1Part1 + r1 == payload.subdata(in: 0..<(256 * Self.kib + 3 * Self.mib)))
        #expect(w2Part1 + r2 == payload.subdata(in: win2Offset..<(win2Offset + 256 * Self.kib + 3 * Self.mib)))
        #expect(elapsed < .seconds(10), "Two live windows must play concurrently without hitting a 20 s suspension stall")
        let log = drive.snapshotRequests()
        try #require(log.count == 2, "Both windows must continue on their original two connections (got \(log.count))")
        #expect(log[0].start == 0 && log[1].start == Int64(win2Offset))
    }

    @Test func restoringOldConnectionAfter45SecondFailedOpenContinuesOnSameConnection() async throws {
        let payload = RemoteCacheWiringTests.payload(0xE606, count: 12 * Self.mib)
        let seekTarget = 6 * Self.mib + 512 * Self.kib
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"restore-45s\"",
            firstByteDelay: .zero, bytesPerSecond: 32 * Double(Self.mib),
            failStartOffset: Int64(seekTarget),
            holdHeadersForRequestIndices: [1]
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerRestore45s-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "restore-45s", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"restore-45s\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: .init(persistent: false), contentType: "video/x-matroska"
        )))

        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        let part1 = try await clientA.readExactly(64 * Self.kib)
        #expect(part1 == payload.subdata(in: 0..<(64 * Self.kib)))

        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekTarget)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)

        // Advance 45 s (> 20 s suspensionLimit) while failed seek waits for response; A must stay alive.
        await clock.advance(by: 45)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0), "Old connection must survive 45 s while seek waits for first byte")

        // Release B's 503 failure, close B, and restore A -> continues on request #0!
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 503)
        clientB.close()

        let more = try await clientA.readExactly(3 * Self.mib)
        #expect(part1 + more == payload.subdata(in: 0..<(64 * Self.kib + 3 * Self.mib)))
        clientA.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        #expect(log.count == 2)
        #expect(log.map(\.start) == [0, Int64(seekTarget)])
        let sentAtB = try #require(log[0].bytesSentAtOtherStart[1])
        #expect(log[0].totalBytesSent > sentAtB + 2 * Self.mib,
                "Request 0 must have resumed streaming after B failed rather than expiring")
    }

    @Test func openingInsideCachedStretchNeedingNoUpstreamDoesNotSuspendExistingRun() async throws {
        let blockSize = 256 * Self.kib
        let total = Int64(10 * blockSize)
        let payload = RemoteCacheWiringTests.payload(0xE707, count: Int(total))
        let url = try #require(URL(string: "https://media.invalid/cached-no-suspend.mkv"))
        let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"n6-v1\""))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerCachedNoSuspend-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 16 * Int64(blockSize), blockSize: Int64(blockSize),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })
        // Pre-cache blocks 0 and 1 (0..<512 KiB).
        for idx in 0..<2 {
            let offset = Int64(idx * blockSize)
            #expect(await store.write(payload.subdata(in: Int(offset)..<Int(offset + Int64(blockSize))),
                                      at: offset, for: identity, contentType: "video/x-matroska"))
        }

        let suspendLog = OSAllocatedUnfairLock(initialState: [Bool]())
        let reqCount = OSAllocatedUnfairLock(initialState: 0)
        let activeOffset = Int64(6 * blockSize)
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { 0 },
            transport: RemoteCacheHTTPTransport { request in
                reqCount.withLock { $0 += 1 }
                let target = try #require(request.url)
                let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                    "Content-Range": "bytes \(activeOffset)-\(total - 1)/\(total)",
                    "Content-Length": "\(total - activeOffset)",
                    "ETag": "\"n6-v1\"",
                ]))
                let step = OSAllocatedUnfairLock(initialState: 0)
                return RemoteCacheHTTPExchange(
                    response: response,
                    next: {
                        let c = step.withLock { $0 += 1; return $0 }
                        if c == 1 { return payload.subdata(in: Int(activeOffset)..<Int(activeOffset + Int64(blockSize))) }
                        try await Task.sleep(for: .seconds(10))
                        return nil
                    },
                    cancel: {},
                    setSuspended: { value in suspendLog.withLock { $0.append(value) } }
                )
            }
        )

        // Reader 1 opens active run at 6 * blockSize.
        let r1 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(r1, method: "GET", rangeHeader: "bytes=\(activeOffset)-", range: activeOffset..<total)
        _ = try await fetcher.read(r1)

        // Reader 2 opens bounded range inside cached blocks 0..<2 (needs NO upstream request) -> must NOT suspend r1!
        let r2 = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(r2, method: "GET", rangeHeader: "bytes=0-\(blockSize - 1)", range: 0..<Int64(blockSize))
        var cachedOut = Data()
        while let chunk = try await fetcher.read(r2) { cachedOut.append(chunk) }
        await fetcher.endReader(r2)

        #expect(cachedOut == payload.subdata(in: 0..<blockSize))
        #expect(reqCount.withLock { $0 } == 1, "Cached open must make zero upstream requests")
        #expect(!suspendLog.withLock { $0 }.contains(true),
                "handoff:N6: opening inside a cached stretch that needs no upstream must never suspend an active run")
        await fetcher.endReader(r1)
        await fetcher.unregister()
    }

    // MARK: - tests:S1 (live grace expiry + permit release) & tests:S4 (ScriptedStreamDrive self-check)

    @Test func graceExpiryCancelsUpstreamExchangeAndReleasesHostPermitAfterGraceDuration() async throws {
        let payload = RemoteCacheWiringTests.payload(0xE808, count: 8 * Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"grace-expiry\"",
                                        firstByteDelay: .zero, bytesPerSecond: 16 * Double(Self.mib))
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")
        let origin = try #require(RemoteCacheHostScheduler.originKey(for: url))

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerGraceExpiry-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 16 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let scheduler = try #require(cache.hostScheduler)
        let identity = RemoteCacheIdentity.drive(id: "grace-expiry", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"grace-expiry\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: .init(persistent: false), contentType: "video/x-matroska"
        )))

        // Open player reader, read 64 KiB, close WITHOUT releasing/unregistering the registration.
        let client = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await client.readExactly(64 * Self.kib) == payload.subdata(in: 0..<(64 * Self.kib)))
        client.close()

        // Wait until both grace timers (orphan run grace + player scheduler grace) are registered.
        try await Self.waitUntil { clock.pendingCount >= 2 }

        // At 1.9 s (< 2 s grace): upstream exchange is still open and host permit + player mark are still held.
        await clock.advance(by: 1.9)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0), "Grace run must stay alive before 2 s grace expires")
        #expect(scheduler.hasActivePlayer(for: origin))
        #expect(scheduler.inFlightCount(for: origin) == 1)

        // Past 2.0 s grace: upstream exchange is cancelled, player grace expires, and all 3 host permits are free.
        await clock.advance(by: 0.2)
        try await drive.waitUntilClosed(requestIndex: 0)
        try await Self.waitUntil { !scheduler.hasActivePlayer(for: origin) && scheduler.inFlightCount(for: origin) == 0 }

        var permits: [RemoteCacheHostScheduler.Permit] = []
        for _ in 0..<RemoteCacheHostScheduler.connectionLimit {
            permits.append(try await scheduler.acquire(host: origin, priority: .background))
        }
        #expect(permits.count == RemoteCacheHostScheduler.connectionLimit)
        for permit in permits { permit.release() }
        await cache.release(local)
    }

    /// tests:T7 / timers:N-4: pin the production timer defaults (2 s grace, 20 s suspension limit, 100 ms close grace)
    /// so an accidental constant change fails here, apart from any timing-based test.
    @Test func productionTimerDefaultsAreTwoSecondGraceTwentySecondSuspensionAndHundredMillisecondCloseGrace() {
        #expect(RemoteRangeFetcher.defaultGraceDuration == .seconds(2))
        #expect(RemoteRangeFetcher.defaultSuspensionLimit == .seconds(20))
        #expect(RemoteRangeFetcher.preemptionCloseGrace == .milliseconds(100))
    }

    @Test func scriptedStreamDriveSelfCheckVerifiesDelayRateAndZeroCorruption() async throws {
        // tests:T1: widen first-byte upper bound to >= 1.0 s for loaded machines and measure rate from
        // server-side chunk timestamps within +-15 % (matching the probe's tolerance).
        let count = 2 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xE909, count: count)
        let cap = 4.0 * Double(Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"self-check\"",
                                        firstByteDelay: .milliseconds(300), bytesPerSecond: cap)
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("check.mkv")

        let t0 = ContinuousClock.now
        let client = try await LoopbackStreamClient.open(url, range: "bytes=0-\(count - 1)")
        let firstByte = Self.seconds(ContinuousClock.now - t0)
        #expect(client.status == 206)
        let received = try await client.readExactly(count)
        client.close()

        let record = try #require(drive.snapshotRequests().first)
        let firstSentAt = try #require(record.firstChunkSentAt)
        let lastSentAt = try #require(record.lastChunkSentAt)
        let measuredRate = Double(record.totalBytesSent) / max(0.001, lastSentAt - firstSentAt)
        #expect(received == payload, "ScriptedStreamDrive must deliver zero corrupted bytes")
        #expect(firstByte >= 0.27 && firstByte <= 1.0,
                "First-byte delay \(firstByte)s must match 0.30s within load-safe tolerance")
        #expect(measuredRate >= cap * 0.85 && measuredRate <= cap * 1.15,
                "Server rate \(measuredRate) B/s must match cap \(cap) B/s within 15% tolerance")
    }

    /// Drive-level proof for the pacing: every chunk's timer fires 6 ms late (a loaded machine; the interval of a 64 KiB chunk
    /// at 4 MiB/s is 15.6 ms). The old pacing waited a full interval after each late chunk and fell to about 0.74 x the cap,
    /// under the self-check's 0.85 bound; with due times that follow elapsed time the lateness does not add up.
    @Test func scriptedStreamDriveKeepsTheCapRateWhenEveryTickIsLate() async throws {
        let count = 2 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xE90A, count: count)
        let cap = 4.0 * Double(Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"late-ticks\"", firstByteDelay: .zero,
                                        bytesPerSecond: cap, chunkLateness: { _ in 0.006 })
        defer { drive.stop() }
        let base = try await drive.start()
        let client = try await LoopbackStreamClient.open(base.appendingPathComponent("late.mkv"), range: "bytes=0-\(count - 1)")
        let received = try await client.readExactly(count)
        client.close()
        let record = try #require(drive.snapshotRequests().first)
        let first = try #require(record.firstChunkSentAt)
        let last = try #require(record.lastChunkSentAt)
        let rate = Double(record.totalBytesSent) / max(0.001, last - first)
        #expect(received == payload)
        #expect(rate >= cap * 0.85 && rate <= cap * 1.15, "rate \(rate) B/s with every tick 6 ms late, cap \(cap) B/s")
    }

    /// Drive-level proof for the burst bound: one 400 ms stall in the middle of the stream is caught up by at most
    /// `maxBurstBytes` of credit plus one chunk, never by the whole 1.6 MiB the stall was worth.
    @Test func scriptedStreamDriveBoundsTheCatchUpBurstAfterAStall() async throws {
        let count = 3 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xE90B, count: count)
        let cap = 4.0 * Double(Self.mib)
        let drive = ScriptedStreamDrive(payload: payload, etag: "\"stall\"", firstByteDelay: .zero, bytesPerSecond: cap,
                                        chunkLateness: { $0 == 8 ? 0.4 : 0 })
        defer { drive.stop() }
        let base = try await drive.start()
        let client = try await LoopbackStreamClient.open(base.appendingPathComponent("stall.mkv"), range: "bytes=0-\(count - 1)")
        let received = try await client.readExactly(count)
        client.close()
        let record = try #require(drive.snapshotRequests().first)
        let chunks = record.chunks
        #expect(received == payload && chunks.count == count / ScriptedStreamDrive.chunkSize)
        // In any window of the stream, bytes sent <= cap x window + burst + one chunk (timestamps are completion times).
        // Derivation: at 4 MiB/s the credit cap is 4 chunks (256 KiB); after the stalled completion the next chunk and
        // the three after it are already due, and the chunk after those is due exactly at that completion, so five
        // chunks (320 KiB) leave back to back. Measured from the stalled completion, the window holds those five chunks
        // minus cap x (a few ms), so `worst` stays below 320 KiB; a clamp one chunk larger would reach 384 KiB.
        let slack = ScriptedStreamDrive.maxBurstBytes + ScriptedStreamDrive.chunkSize
        var worst = 0.0
        for i in chunks.indices {
            var bytes = 0
            for j in chunks.indices where j > i {
                bytes += chunks[j].bytes
                worst = max(worst, Double(bytes) - cap * (chunks[j].at - chunks[i].at))
            }
        }
        #expect(worst <= Double(slack), "a catch-up burst of \(Int(worst)) B exceeds the bound \(slack) B")
    }

    // MARK: - Fix Round 2 Item 3 (handoff 5d / F3 / F5): Virtual-clock timer rules

    /// Item 3(a): Open-before-close with the old reader kept open (not actively reading further, so
    /// Rule 2c's 100 ms parked-reader resume does not apply): after the new run's first byte, the old
    /// run's 20 s suspension count starts fresh (alive at +19.9 s, closed at +20.1 s without streaming to EOF).
    /// Testing both 15 s (< 20 s) and 25 s (> 20 s) first-byte waits pins syncAllTimers deferral.
    @Test(arguments: [15.0, 25.0])
    func openBeforeCloseWithOldReaderKeptOpenRestarts20sTimerAfterNewRunFirstByte(delaySeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xF13A, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"fix2-3a\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            holdHeadersForRequestIndices: [1]
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFix2-3a-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
                                    minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
                                    freeSpace: { _ in 1 << 30 })
        let identity = RemoteCacheIdentity.drive(id: "fix2-3a-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"fix2-3a\""))
        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store,
            clock: { clock.now },
            transport: .live(),
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )

        // 1. Open reader A at 0, read 1 MiB, and keep reader A OPEN without calling read(A) again
        //    (so A stays live with waitingForBytes == false; Rule 2c does not resume run 0).
        let readerA = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        _ = try await fetcher.open(readerA, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(payload.count))
        var partA = Data()
        while partA.count < Self.mib {
            let chunk = try #require(try await fetcher.read(readerA))
            partA.append(chunk)
        }
        #expect(partA == payload.subdata(in: 0..<partA.count))

        // 2. Open reader B far away -> preempts run 0; hold B's first byte for `delaySeconds`.
        let seekOffset = Int64(8 * Self.mib + 384 * Self.kib)
        let readerB = await fetcher.beginReader(upstream: RemoteCacheUpstream(url: url), priority: .player, persistent: true)
        let openBTask = Task {
            try await fetcher.open(readerB, method: "GET", rangeHeader: "bytes=\(seekOffset)-", range: seekOffset..<Int64(payload.count))
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        // Let any timer tasks scheduled at B's arrival enter `clock.sleep` before advancing the virtual clock.
        try await Task.sleep(for: .milliseconds(30))
        await clock.advance(by: delaySeconds)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Old run must stay alive while B waits \(Int(delaySeconds)) s for its first byte")

        // 3. Release B's headers and read B's first bytes while keeping reader A OPEN.
        drive.releaseHeaders(forRequestIndex: 1)
        let headB = try await openBTask.value
        #expect(headB.status == 206)
        let chunkB = try #require(try await fetcher.read(readerB))
        #expect(!chunkB.isEmpty && chunkB == payload.subdata(in: Int(seekOffset)..<(Int(seekOffset) + chunkB.count)))

        // 4. After B's first byte, A's 20 s suspension timer must start fresh: alive at +19.9 s, closed at +20.1 s.
        try await Self.waitUntil { clock.hasPending(duration: 20.0) }
        #expect(!clock.hasPending(duration: 0.1), "Rule 2c parked-resume timer must not arm when A is not reading")
        await clock.advance(by: 19.9)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Old run with kept-open reader must stay alive at +19.9 s after B's first byte (delay=\(Int(delaySeconds))s)")
        await clock.advance(by: 0.2)
        try await drive.waitUntilClosed(requestIndex: 0)

        let log = drive.snapshotRequests()
        #expect(log.count == 2)
        #expect(log[0].totalBytesSent < 6 * Self.mib,
                "Request 0 must close from the 20 s suspension timer, not by resuming to EOF (sent \(log[0].totalBytesSent) B)")

        await fetcher.endReader(readerB)
        await fetcher.endReader(readerA)
        await fetcher.unregister()
    }

    /// Item 3(b) — fail path: close-before-open where the new run fails (503) during its first-byte wait
    /// cancels the old orphan run 2 s after that failure (alive at +1.9 s, closed at +2.1 s).
    @Test(arguments: [1.0, 25.0])
    func closeBeforeOpenCancelsOrphanRunTwoSecondsAfterNewRunFailure(delaySeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xF13B, count: 16 * Self.mib)
        let seekOffset = 8 * Self.mib + 512 * Self.kib
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"fix2-3b-fail\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            failStartOffset: Int64(seekOffset),
            holdHeadersForRequestIndices: [1]
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFix2-3bFail-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "fix2-3b-fail-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"fix2-3b-fail\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        // 1. Open A at 0, read 1 MiB, close A (CBO) and confirm A's grace timer arms.
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await clientA.readExactly(Self.mib) == payload.subdata(in: 0..<Self.mib))
        clientA.close()
        try await Self.waitUntil { clock.pendingCount(duration: 2.0) >= 2 }

        // 2. Open B far away (will fail with 503); wait delaySeconds while B awaits its first byte.
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        // Let any timer tasks scheduled at B's arrival enter `clock.sleep` before advancing the virtual clock.
        try await Task.sleep(for: .milliseconds(30))
        await clock.advance(by: delaySeconds)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Orphan head run must survive while B waits \(delaySeconds) s for its first byte")

        // 3. Release B's 503 failure -> orphan grace resumes fresh for 2 s: alive at +1.9 s, closed at +2.1 s.
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 503)
        clientB.close()

        let graceFloor = clock.now + 1.99
        // timers:S-2: both fresh 2 s timers have entered the virtual clock before it moves: B's player grace and the
        // orphan run's grace (a count of 1 would let the run's grace Task start after `advance` and miss +1.9 s).
        try await Self.waitUntil { clock.pendingCount(duration: 2.0, deadlineAtLeast: graceFloor) >= 2 }
        await clock.advance(by: 1.9)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Orphan run must remain alive at +1.9 s after B's 503 failure (delay=\(delaySeconds)s)")
        await clock.advance(by: 0.2)
        try await drive.waitUntilClosed(requestIndex: 0)
        await cache.release(local)
    }

    /// Item 3(b) — cancel path: close-before-open where the new run is cancelled during its first-byte
    /// wait cancels the old orphan run 2 s after that cancellation (alive at +1.9 s, closed at +2.1 s).
    @Test(arguments: [1.0, 25.0])
    func closeBeforeOpenCancelsOrphanRunTwoSecondsAfterNewRunCancellation(delaySeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xF13C, count: 16 * Self.mib)
        let seekOffset = 8 * Self.mib + 512 * Self.kib
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"fix2-3b-cancel\"",
            firstByteDelay: .zero, bytesPerSecond: 12 * Double(Self.mib),
            holdHeadersForRequestIndices: [1]
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFix2-3bCancel-\(Int(delaySeconds))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "fix2-3b-cancel-\(Int(delaySeconds))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"fix2-3b-cancel\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url), contentType: "video/x-matroska"
        )))

        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await clientA.readExactly(Self.mib) == payload.subdata(in: 0..<Self.mib))
        clientA.close()
        try await Self.waitUntil { clock.pendingCount(duration: 2.0) >= 2 }

        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(seekOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        // Let any timer tasks scheduled at B's arrival enter `clock.sleep` before advancing the virtual clock.
        try await Task.sleep(for: .milliseconds(30))
        await clock.advance(by: delaySeconds)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0))

        // Cancel client B mid-wait (closes loopback TCP socket -> proxy calls endReader(B)).
        clientBTask.cancel()
        _ = try? await clientBTask.value
        try await drive.waitUntilClosed(requestIndex: 1)

        // Wait for B's endReader to finish and any freshly armed grace timers to enter `clock.sleep`.
        let graceFloor = clock.now + 1.99
        // timers:S-2: both fresh 2 s timers have entered the virtual clock before it moves: B's player grace and the
        // orphan run's grace (a count of 1 would let the run's grace Task start after `advance` and miss +1.9 s).
        try await Self.waitUntil { clock.pendingCount(duration: 2.0, deadlineAtLeast: graceFloor) >= 2 }
        await clock.advance(by: 1.9)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0),
                "Orphan run must remain alive at +1.9 s after B's cancellation (delay=\(delaySeconds)s)")
        await clock.advance(by: 0.2)
        try await drive.waitUntilClosed(requestIndex: 0)
        await cache.release(local)
    }

    /// Item 3(c): Head run's grace runs 2 s from the index reader's first byte; index read < 2 s keeps
    /// the head alive (1 head request), while index read > 2 s expires it (2 head requests).
    @Test(arguments: [1.5, 2.5])
    func indexReadGraceKeepsHeadUnderTwoSecondsAndReRequestsHeadPastTwoSeconds(indexReadSeconds: Double) async throws {
        let payload = RemoteCacheWiringTests.payload(0xF13D, count: 16 * Self.mib)
        let drive = ScriptedStreamDrive(
            payload: payload, etag: "\"fix2-3c\"",
            firstByteDelay: .zero, bytesPerSecond: 16 * Double(Self.mib),
            holdHeadersForRequestIndices: [1], holdFirstBodyAfter: 512 * Self.kib
        )
        defer { drive.stop() }
        let base = try await drive.start()
        let url = base.appendingPathComponent("movie.mkv")

        let clock = VirtualTimerClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFix2-3c-\(Int(indexReadSeconds * 10))-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteMediaCache(
            root: root, capacity: 32 * Int64(Self.mib), blockSize: Int64(Self.mib),
            minimumFreeSpace: 0, now: { Date(timeIntervalSinceReferenceDate: 0) },
            freeSpace: { _ in 1 << 30 },
            clock: { clock.now },
            suspensionLimit: .seconds(20),
            graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )
        let identity = RemoteCacheIdentity.drive(id: "fix2-3c-\(Int(indexReadSeconds * 10))", path: "/movie.mkv",
                                                 totalLength: Int64(payload.count), validator: .etag("\"fix2-3c\""))
        let local = try #require(await cache.localURL(for: RemoteCacheDescriptor(
            identity: identity, upstream: RemoteCacheUpstream(url: url),
            options: .init(persistent: false), contentType: "video/x-matroska"
        )))

        // 1. Probe head at 0, read 256 KiB, close A.
        let clientA = try await LoopbackStreamClient.open(local, range: "bytes=0-")
        #expect(try await clientA.readExactly(256 * Self.kib) == payload.subdata(in: 0..<(256 * Self.kib)))
        clientA.close()
        try await Self.waitUntil { clock.pendingCount(duration: 2.0) >= 2 }

        // 2. Open index reader B at last 1 MiB; hold its first byte for 25 s -> head survives.
        let indexOffset = 15 * Self.mib
        let clientBTask = Task {
            try await LoopbackStreamClient.open(local, range: "bytes=\(indexOffset)-")
        }
        try await drive.waitForArrival(ofRequestIndex: 1)
        await clock.advance(by: 25.0)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!drive.isClosed(requestIndex: 0))

        // 3. Release B's headers and read its first 64 KiB -> B has its first byte, starting A's 2 s grace.
        drive.releaseHeaders(forRequestIndex: 1)
        let clientB = try await clientBTask.value
        #expect(clientB.status == 206)
        let idxPart1 = try await clientB.readExactly(64 * Self.kib)
        #expect(idxPart1 == payload.subdata(in: indexOffset..<(indexOffset + 64 * Self.kib)))
        try await Self.waitUntil { clock.hasPending(duration: 2.0) }

        // 4. Advance virtual clock by `indexReadSeconds` (1.5 s vs 2.5 s) while index read completes.
        await clock.advance(by: indexReadSeconds)
        if indexReadSeconds > 2.0 {
            try await drive.waitUntilClosed(requestIndex: 0)
        } else {
            try await Task.sleep(for: .milliseconds(20))
            #expect(!drive.isClosed(requestIndex: 0))
        }
        let idxPart2 = try await clientB.readExactly(Self.mib - 64 * Self.kib)
        #expect(idxPart1 + idxPart2 == payload.subdata(in: indexOffset..<(indexOffset + Self.mib)))
        clientB.close()

        // 5. C resumes at 256 KiB: the gate keeps non-persistent block 0 in memory until C attaches.
        let clientC = try await LoopbackStreamClient.open(local, range: "bytes=\(256 * Self.kib)-")
        drive.releaseFirstBody() // After expiry the original request is already closed.
        #expect(clientC.status == 206)
        #expect(try await clientC.readExactly(Self.mib) == payload.subdata(in: (256 * Self.kib)..<(256 * Self.kib + Self.mib)))
        clientC.close()
        await cache.release(local)

        let log = drive.snapshotRequests()
        let headRequests = log.filter { $0.start < Int64(Self.mib) }
        if indexReadSeconds < 2.0 {
            #expect(headRequests.count == 1, "Index read < 2 s must reuse the head run (got \(headRequests.count))")
            #expect(log.count == 2)
        } else {
            #expect(headRequests.count == 2, "Index read > 2 s must expire and re-request the head (got \(headRequests.count))")
            #expect(log.count == 3)
        }
    }

    /// Item 3(d) / handoff:F5: With two preemptors B and C, the old run must NOT resume after B gets its
    /// first byte while C is still waiting for its first byte; once C also gets its first byte, it resumes.
    @Test func twoPreemptorsKeepOldRunSuspendedUntilBothHaveFirstByte() async throws {
        let total = 14 * Self.mib
        let payload = RemoteCacheWiringTests.payload(0xF13E, count: total)
        let url = try #require(URL(string: "https://media.invalid/two-preemptors.mkv"))
        let identity = RemoteCacheIdentity.drive(id: "fix2-3d", path: "/two-preemptors.mkv",
                                                 totalLength: Int64(total), validator: .etag("\"fix2-3d\""))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerFix2-3d-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteByteStore(root: root, capacity: 0, blockSize: Int64(Self.mib),
                                    minimumFreeSpace: 0, freeSpace: { _ in 0 })

        let clock = VirtualTimerClock()
        let enteredChunk2 = AsyncStream<Void>.makeStream()
        defer { enteredChunk2.continuation.finish() }
        let gates = OSAllocatedUnfairLock(initialState: (
            open: Set<Int>(),
            waiters: [Int: [CheckedContinuation<Void, Never>]](),
            arrived: Set<Int>(),
            suspended0: false,
            requests: [Int64]()
        ))
        func releaseGate(_ id: Int) {
            let waiters = gates.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.open.insert(id)
                return s.waiters.removeValue(forKey: id) ?? []
            }
            waiters.forEach { $0.resume() }
        }
        let waitGate: @Sendable (Int) async -> Void = { id in
            await withCheckedContinuation { cont in
                let ready = gates.withLock { s -> Bool in
                    if s.open.contains(id) { return true }
                    s.waiters[id, default: []].append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }
        defer {
            for id in 0..<4 { releaseGate(id) }
        }

        let transport = RemoteCacheHTTPTransport { request in
            let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
            let start = Int64(range.dropFirst(6).split(separator: "-").first ?? "0") ?? 0
            let reqIdx = gates.withLock { s -> Int in
                let idx = s.requests.count
                s.requests.append(start)
                s.arrived.insert(idx)
                return idx
            }
            if reqIdx == 1 || reqIdx == 2 {
                // Hold B (req 1) and C (req 2) headers until explicitly released.
                await waitGate(reqIdx)
            }
            let target = try #require(request.url)
            let resp = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                "Content-Length": "\(total - Int(start))",
                "Accept-Ranges": "bytes",
                "ETag": "\"fix2-3d\"",
            ]))
            let step = OSAllocatedUnfairLock(initialState: 0)
            return RemoteCacheHTTPExchange(
                response: resp,
                next: {
                    let c = step.withLock { $0 += 1; return $0 }
                    if reqIdx == 0 {
                        if c == 1 { return payload.subdata(in: 0..<(64 * Self.kib)) }
                        if c == 2 {
                            enteredChunk2.continuation.yield(())
                            await waitGate(0)
                            return payload.subdata(in: (64 * Self.kib)..<(128 * Self.kib))
                        }
                        if c == 3 {
                            return payload.subdata(in: (128 * Self.kib)..<(192 * Self.kib))
                        }
                        return nil
                    }
                    let lo = Int(start)
                    let hi = min(total, lo + 64 * Self.kib)
                    return c == 1 ? payload.subdata(in: lo..<hi) : nil
                },
                cancel: {},
                setSuspended: { value in
                    if reqIdx == 0 { gates.withLock { $0.suspended0 = value } }
                }
            )
        }

        let fetcher = RemoteRangeFetcher(
            identity: identity, store: store, clock: { clock.now }, transport: transport,
            suspensionLimit: .seconds(20), graceDuration: .seconds(2),
            timerSleep: { try await clock.sleep(for: $0) }
        )

        // 1. Reader A opens at 0 and reads 64 KiB; wait until run 0 has entered chunk 2's gate.
        let rA = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: false)
        _ = try await fetcher.open(rA, method: "GET", rangeHeader: "bytes=0-", range: 0..<Int64(total))
        let aPart1 = try #require(try await fetcher.read(rA))
        #expect(aPart1 == payload.subdata(in: 0..<(64 * Self.kib)))
        var chunk2Iter = enteredChunk2.stream.makeAsyncIterator()
        _ = await chunk2Iter.next()

        // 2. Open preemptor B (6 MiB) -> preempts run 0; let B get its first byte so B is still in
        //    run 0's preemptedBy with awaitingFirstByte == false.
        let bOffset = Int64(6 * Self.mib)
        let cOffset = Int64(10 * Self.mib)
        let rB = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: false)
        let bOpen = Task { try await fetcher.open(rB, method: "GET", rangeHeader: "bytes=\(bOffset)-", range: bOffset..<Int64(total)) }
        try await Self.waitUntil { gates.withLock { $0.arrived.contains(1) } }
        #expect(gates.withLock { $0.suspended0 } == true)

        releaseGate(1)
        _ = try await bOpen.value
        let bChunk = try #require(try await fetcher.read(rB))
        #expect(bChunk == payload.subdata(in: Int(bOffset)..<(Int(bOffset) + 64 * Self.kib)))

        // Drain run 0's single in-flight chunk 2 so run 0 reaches waitWhileSuspended(run) before chunk 3,
        // then park reader A waiting for chunk 3 -> with only post-first-byte B, the 100 ms timer arms.
        releaseGate(0)
        let aPart2 = try #require(try await fetcher.read(rA))
        #expect(aPart2 == payload.subdata(in: (64 * Self.kib)..<(128 * Self.kib)))
        let aFinished = OSAllocatedUnfairLock(initialState: false)
        let aRead3 = Task { () -> Data? in
            let d = try await fetcher.read(rA)
            aFinished.withLock { $0 = true }
            return d
        }
        try await Self.waitUntil { clock.hasPending(duration: 0.1) }

        // 3. Before the 100 ms timer fires, open second preemptor C (10 MiB) whose headers are held.
        //    run 0 now has TWO preemptors {B (post-first-byte), C (awaiting first byte)}.
        let rC = await fetcher.beginReader(upstream: .init(url: url), priority: .player, persistent: false)
        let cOpen = Task { try await fetcher.open(rC, method: "GET", rangeHeader: "bytes=\(cOffset)-", range: cOffset..<Int64(total)) }
        try await Self.waitUntil { gates.withLock { $0.arrived.contains(2) } }

        // Advance virtual clock 5 s (50x preemptionCloseGrace): run 0 MUST stay suspended while C awaits first byte!
        await clock.advance(by: 5.0)
        try await Task.sleep(for: .milliseconds(20))
        #expect(gates.withLock { $0.suspended0 } == true,
                "Old run must remain suspended while second preemptor C is still waiting for its first byte")
        #expect(aFinished.withLock { $0 } == false)
        #expect(!clock.hasPending(duration: 0.1), "100 ms resume timer must not arm while C awaits first byte")

        // 4. Now release C so C gets its first byte too -> 100 ms resume timer arms and resumes run 0 cleanly!
        releaseGate(2)
        _ = try await cOpen.value
        let cChunk = try #require(try await fetcher.read(rC))
        #expect(cChunk == payload.subdata(in: Int(cOffset)..<(Int(cOffset) + 64 * Self.kib)))

        try await Self.waitUntil { clock.hasPending(duration: 0.1) }
        await clock.advance(by: 0.15)
        let aPart3 = try #require(try await aRead3.value)
        #expect(aPart3 == payload.subdata(in: (128 * Self.kib)..<(192 * Self.kib)))
        #expect(gates.withLock { $0.requests.count } == 3,
                "Resuming run 0 after both preemptors have first byte must reuse run 0 (no 4th request)")

        await fetcher.endReader(rA)
        await fetcher.endReader(rB)
        await fetcher.endReader(rC)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Polls `drive.bytesSent(requestIndex:)` until it remains completely unchanged across `flatFor`
    /// (bounded by `maxWait` so a broken unsuspended run fails fast instead of hanging).
    private static func waitForFlatBytesSent(on drive: ScriptedStreamDrive, requestIndex: Int,
                                             flatFor: Duration = .milliseconds(200),
                                             maxWait: Duration = .milliseconds(500)) async {
        let deadline = ContinuousClock.now + maxWait
        var last = -1
        var stableSince = ContinuousClock.now
        while ContinuousClock.now < deadline {
            let current = drive.bytesSent(requestIndex: requestIndex)
            if current != last {
                last = current
                stableSince = ContinuousClock.now
            } else if ContinuousClock.now - stableSince >= flatFor {
                return
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    @Test(arguments: [true, false], [true, false])
    func scriptedDriveWaitsFailOnCancellation(waitForArrival: Bool, cancelBeforeRegistration: Bool) async throws {
        let drive = ScriptedStreamDrive(payload: Data(), etag: "\"cancel-wait\"", firstByteDelay: .zero, bytesPerSecond: 1)
        defer { drive.stop() }
        let registration = AsyncStream<Void>.makeStream()
        defer { registration.continuation.finish() }
        let waiter = Task<Void, Error> {
            if cancelBeforeRegistration { withUnsafeCurrentTask { $0?.cancel() } }
            let onRegistered: @Sendable () -> Void = { _ = registration.continuation.yield(()) }
            if waitForArrival {
                try await drive.waitForArrival(ofRequestIndex: 0, onRegistered: onRegistered)
            } else {
                try await drive.waitUntilClosed(requestIndex: 0, onRegistered: onRegistered)
            }
        }
        try await withTaskCancellationHandler {
            if !cancelBeforeRegistration {
                var iterator = registration.stream.makeAsyncIterator()
                let registered = await iterator.next()
                try #require(registered != nil)
                waiter.cancel()
            }
            do {
                try await waiter.value
                Issue.record("A cancelled drive wait must throw CancellationError")
            } catch is CancellationError {
                // Expected: no request arrives or closes, and stop() has not been called.
            }
            try Task.checkCancellation()
        } onCancel: {
            waiter.cancel()
            // A regression must not leave the test's timeout parked behind the child task.
            drive.stop()
        }
    }

    // MARK: - Helpers

    /// Deterministic virtual clock & timer queue so slow-drive tests verify exact 2 s / 20 s / 25 s / 45 s
    /// timer interactions in milliseconds without wall-clock sleeps.
    private final class VirtualTimerClock: @unchecked Sendable {
        private struct Entry {
            let id: UUID
            let duration: TimeInterval
            let deadline: TimeInterval
            let continuation: CheckedContinuation<Void, Error>
        }

        private let lock = NSLock()
        private var current: TimeInterval = 0
        private var entries: [Entry] = []

        var now: TimeInterval { lock.withLock { current } }
        var pendingCount: Int { lock.withLock { entries.count } }

        func hasPending(duration: TimeInterval, tolerance: TimeInterval = 0.001) -> Bool {
            lock.withLock { entries.contains { abs($0.duration - duration) <= tolerance } }
        }

        func pendingCount(duration: TimeInterval, tolerance: TimeInterval = 0.001,
                          deadlineAtLeast minDeadline: TimeInterval = -.infinity) -> Int {
            lock.withLock {
                entries.filter { abs($0.duration - duration) <= tolerance && $0.deadline >= minDeadline }.count
            }
        }

        func sleep(for duration: Duration) async throws {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            guard seconds > 0 else {
                try Task.checkCancellation()
                return
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let alreadyCancelled: Bool = lock.withLock {
                        if Task.isCancelled { return true }
                        entries.append(Entry(id: id, duration: seconds, deadline: current + seconds, continuation: continuation))
                        return false
                    }
                    if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let removed: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    guard let idx = self.entries.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.entries.remove(at: idx).continuation
                }
                removed?.resume(throwing: CancellationError())
            }
        }

        func advance(by delta: TimeInterval) async {
            let ready: [CheckedContinuation<Void, Error>] = lock.withLock {
                current += delta
                let fired = entries.filter { $0.deadline <= current }.sorted { $0.deadline < $1.deadline }
                entries.removeAll { $0.deadline <= current }
                return fired.map(\.continuation)
            }
            for cont in ready { cont.resume() }
            // Let woken timer tasks settle on the fetcher actor.
            for _ in 0..<8 { await Task.yield() }
        }
    }

    private static func fetchRange(_ url: URL, range: String, expectedCount: Int) async throws -> Data {
        let client = try await LoopbackStreamClient.open(url, range: range)
        defer { client.close() }
        return try await client.readExactly(expectedCount)
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<3_000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if condition() { return }
        throw URLError(.timedOut)
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval
        init(_ initial: TimeInterval) { self.value = initial }
        var now: TimeInterval { lock.withLock { value } }
        func set(_ next: TimeInterval) { lock.withLock { value = next } }
    }

    /// In-process controlled transport for deterministic S14 rate-window tests without wall-clock sleeps.
    private actor ControlledRateWire {
        private let payload: Data
        private let etag: String
        private let clock: MutableClock
        private var recordedStarts: [Int64] = []
        private var queues: [Int: [Data?]] = [:]
        private var offsets: [Int: Int] = [:]
        private var waiters: [Int: CheckedContinuation<Data?, Error>] = [:]
        private var cancelled: Set<Int> = []

        init(payload: Data, etag: String, clock: MutableClock) {
            self.payload = payload
            self.etag = etag
            self.clock = clock
        }

        func starts() -> [Int64] { recordedStarts }

        func send(_ request: URLRequest) async throws -> RemoteCacheHTTPExchange {
            let url = try #require(request.url)
            let field = try #require(request.value(forHTTPHeaderField: "Range"))
            let parts = field.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            let lo = try #require(parts.first.flatMap { Int($0) })
            let hi = (parts.count > 1 && !parts[1].isEmpty) ? try #require(Int(parts[1])) : (payload.count - 1)
            let index = recordedStarts.count
            recordedStarts.append(Int64(lo))
            offsets[index] = lo
            queues[index] = []
            let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
                "Content-Range": "bytes \(lo)-\(hi)/\(payload.count)",
                "Content-Length": "\(hi - lo + 1)",
                "Accept-Ranges": "bytes",
                "ETag": etag,
                "Content-Type": "video/x-matroska",
            ]))
            return RemoteCacheHTTPExchange(
                response: response,
                next: { try await self.next(index) },
                cancel: { Task { await self.cancel(index) } }
            )
        }

        func push(index: Int, count: Int, advanceClockTo time: TimeInterval) {
            clock.set(time)
            let start = offsets[index] ?? 0
            let end = min(payload.count, start + count)
            offsets[index] = end
            let chunk = payload.subdata(in: start..<end)
            if let waiter = waiters.removeValue(forKey: index) {
                waiter.resume(returning: chunk)
            } else {
                queues[index, default: []].append(chunk)
            }
        }

        private func next(_ index: Int) async throws -> Data? {
            if cancelled.contains(index) { throw CancellationError() }
            if var q = queues[index], !q.isEmpty {
                let first = q.removeFirst()
                queues[index] = q
                return first
            }
            return try await withCheckedThrowingContinuation { continuation in
                if cancelled.contains(index) { continuation.resume(throwing: CancellationError()) }
                else { waiters[index] = continuation }
            }
        }

        private func cancel(_ index: Int) {
            cancelled.insert(index)
            if let waiter = waiters.removeValue(forKey: index) {
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    /// Loopback HTTP server with first-byte delay, bandwidth throttle, optional per-request header gating,
    /// and exact per-request log snapshots (recording how many bytes every open request had sent when each
    /// subsequent request arrived and when gated headers were released).
    private final class ScriptedStreamDrive: @unchecked Sendable {
        struct RequestRecord: Sendable {
            let index: Int
            let start: Int64
            let totalBytesSent: Int
            let bytesSentAtOtherStart: [Int: Int]
            let bytesSentAtHeaderRelease: [Int: Int]
            let bytesSentBeforeTailEnd: Int
            let firstChunkSentAt: Double?
            let lastChunkSentAt: Double?
            /// Completion time (system uptime) and size of every body chunk, in send order.
            let chunks: [(at: Double, bytes: Int)]
            let closed: Bool
        }

        private final class Entry {
            let index: Int
            let connection: NWConnection
            let start: Int64
            let end: Int64
            var cursor: Int64
            var bytesSent = 0
            var bytesSentAtOtherStart: [Int: Int] = [:]
            var bytesSentAtHeaderRelease: [Int: Int] = [:]
            var bytesSentBeforeTailEnd = 0
            var firstChunkSentAt: Double?
            var lastChunkSentAt: Double?
            var chunks: [(at: Double, bytes: Int)] = []
            var bodyHeld = false
            var bodyReleased = false
            /// System uptime at which the next body chunk is due on the byte-rate schedule (nil before the first chunk).
            var nextDue: Double?
            var done = false
            var failWith503 = false
            var timer: DispatchSourceTimer?

            init(index: Int, connection: NWConnection, start: Int64, end: Int64) {
                self.index = index
                self.connection = connection
                self.start = start
                self.end = end
                self.cursor = start
            }
        }

        private let payload: Data
        private let etag: String
        private let firstByteDelay: Duration
        private let bytesPerSecond: Double
        private let failStartOffset: Int64?
        private let holdHeadersForRequestIndices: Set<Int>
        private let holdFirstBodyAfter: Int?
        private let catchUpLateChunks: Bool
        private let chunkLateness: (@Sendable (Int) -> Double)?
        private let queue = DispatchQueue(label: "Flayer.Tests.ScriptedStreamDrive")
        private let lock = NSLock()
        private var listener: NWListener?
        private var stopped = false
        private var entries: [Entry] = []
        private var heldHeaderEntries: [Int: Entry] = [:]
        private var releasedHeaderIndices: Set<Int> = []
        private enum WaitEvent: Hashable, Sendable {
            case arrival(Int)
            case close(Int)
        }
        private typealias WaitContinuation = CheckedContinuation<Void, Error>
        private var waiters: [WaitEvent: [UUID: WaitContinuation]] = [:]

        /// Chunk size of the paced body.
        static let chunkSize = 64 * 1024
        /// By default pacing follows the elapsed-time schedule: a late tick can catch up within `maxBurstBytes`
        /// of credit (plus one due chunk). The rate checks rely on that credit. Suspension byte-allowance
        /// tests disable catch-up: a burst before suspension can change the amount accepted by the
        /// connection afterwards, independent of whether the product suspended on time.
        static let maxBurstBytes = 256 * 1024

        /// `chunkLateness` is a test hook: seconds added to the wait before body chunk `n` (0-based, per request) on top of
        /// its due time, standing in for a late timer tick. Only catch-up mode keeps the old due schedule after a late chunk.
        init(payload: Data, etag: String, firstByteDelay: Duration, bytesPerSecond: Double,
             failStartOffset: Int64? = nil, holdHeadersForRequestIndices: Set<Int> = [], holdFirstBodyAfter: Int? = nil,
             catchUpLateChunks: Bool = true, chunkLateness: (@Sendable (Int) -> Double)? = nil) {
            self.catchUpLateChunks = catchUpLateChunks
            self.chunkLateness = chunkLateness
            self.payload = payload
            self.etag = etag
            self.firstByteDelay = firstByteDelay
            self.bytesPerSecond = bytesPerSecond
            self.failStartOffset = failStartOffset
            self.holdHeadersForRequestIndices = holdHeadersForRequestIndices
            self.holdFirstBodyAfter = holdFirstBodyAfter
        }

        deinit { stop() }

        func start() async throws -> URL {
            let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.accept(connection)
            }
            let shouldCancel = lock.withLock { () -> Bool in
                if stopped { return true }
                listener = created
                return false
            }
            if shouldCancel { created.cancel(); throw CancellationError() }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        func stop() {
            let (active, all, waiters) = lock.withLock { () -> (NWListener?, [Entry], [WaitContinuation]) in
                stopped = true
                let active = listener; listener = nil
                let w = self.waiters.values.flatMap { $0.values }
                self.waiters.removeAll()
                heldHeaderEntries.removeAll()
                return (active, entries, w)
            }
            active?.cancel()
            for entry in all {
                entry.timer?.cancel()
                entry.connection.cancel()
            }
            waiters.forEach { $0.resume() }
        }

        func snapshotRequests() -> [RequestRecord] {
            lock.withLock {
                entries.map {
                    RequestRecord(index: $0.index, start: $0.start, totalBytesSent: $0.bytesSent,
                                  bytesSentAtOtherStart: $0.bytesSentAtOtherStart,
                                  bytesSentAtHeaderRelease: $0.bytesSentAtHeaderRelease,
                                  bytesSentBeforeTailEnd: $0.bytesSentBeforeTailEnd,
                                  firstChunkSentAt: $0.firstChunkSentAt,
                                  lastChunkSentAt: $0.lastChunkSentAt,
                                  chunks: $0.chunks,
                                  closed: $0.done)
                }
            }
        }

        func isClosed(requestIndex index: Int) -> Bool {
            lock.withLock { entries.indices.contains(index) ? entries[index].done : false }
        }

        func bytesSent(requestIndex index: Int) -> Int {
            lock.withLock { entries.indices.contains(index) ? entries[index].bytesSent : 0 }
        }

        func waitForArrival(ofRequestIndex index: Int, onRegistered: (@Sendable () -> Void)? = nil) async throws {
            try await wait(for: .arrival(index), onRegistered: onRegistered)
        }

        func waitUntilClosed(requestIndex index: Int, onRegistered: (@Sendable () -> Void)? = nil) async throws {
            try await wait(for: .close(index), onRegistered: onRegistered)
        }

        private func wait(for event: WaitEvent, onRegistered: (@Sendable () -> Void)?) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: WaitContinuation) in
                    let result: Result<Void, Error>? = lock.withLock {
                        // Cancellation can precede registration. Checking under the same lock closes that race.
                        if Task.isCancelled { return .failure(CancellationError()) }
                        if stopped { return .success(()) }
                        switch event {
                        case .arrival(let index):
                            if entries.count > index { return .success(()) }
                        case .close(let index):
                            if entries.indices.contains(index) && entries[index].done { return .success(()) }
                        }
                        waiters[event, default: [:]][id] = continuation
                        return nil
                    }
                    if let result { continuation.resume(with: result) }
                    else { onRegistered?() }
                }
            } onCancel: {
                let removed: WaitContinuation? = self.lock.withLock {
                    let waiter = self.waiters[event]?.removeValue(forKey: id)
                    if self.waiters[event]?.isEmpty == true { self.waiters.removeValue(forKey: event) }
                    return waiter
                }
                removed?.resume(throwing: CancellationError())
            }
            try Task.checkCancellation()
        }

        func releaseHeaders(forRequestIndex index: Int) {
            let entry: Entry? = lock.withLock {
                releasedHeaderIndices.insert(index)
                for existing in entries where existing.index != index {
                    existing.bytesSentAtHeaderRelease[index] = existing.bytesSent
                }
                return heldHeaderEntries.removeValue(forKey: index)
            }
            guard let entry else { return }
            queue.async { [weak self] in
                self?.dispatchResponse(for: entry)
            }
        }

        /// Release before parking is remembered; release after close never revives a request.
        func releaseFirstBody() {
            let parked: Entry? = lock.withLock {
                guard !stopped, let first = entries.first, !first.done, !first.bodyReleased else { return nil }
                first.bodyReleased = true
                guard first.bodyHeld else { return nil }
                first.bodyHeld = false
                return first
            }
            if let parked { queue.async { [weak self] in self?.sendNextChunk(parked) } }
        }

        private func accept(_ connection: NWConnection) {
            if lock.withLock({ stopped }) { connection.cancel(); return }
            connection.start(queue: queue)
            receive(connection, pending: Data())
        }

        private func receive(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
                guard let self, error == nil else { connection.cancel(); return }
                let data = pending + (chunk ?? Data())
                if let request = LoopbackHTTPServer.parse(data) {
                    self.handle(request, on: connection)
                } else if !end, data.count < 16 * 1024 {
                    self.receive(connection, pending: data)
                } else {
                    connection.cancel()
                }
            }
        }

        private func handle(_ request: LoopbackHTTPServer.Request, on connection: NWConnection) {
            let range = request.header("range").flatMap { LoopbackHTTPServer.byteRange($0, length: payload.count) }
            let span = range ?? 0..<payload.count
            let (entry, hold, waiters): (Entry, Bool, [WaitContinuation]) = lock.withLock {
                let idx = entries.count
                for existing in entries {
                    existing.bytesSentAtOtherStart[idx] = existing.bytesSent
                }
                let created = Entry(index: idx, connection: connection,
                                    start: Int64(span.lowerBound), end: Int64(span.upperBound))
                if let fail = failStartOffset, created.start == fail {
                    created.failWith503 = true
                }
                entries.append(created)
                let shouldHold = holdHeadersForRequestIndices.contains(idx) && !releasedHeaderIndices.contains(idx)
                if shouldHold { heldHeaderEntries[idx] = created }
                let w = self.waiters.removeValue(forKey: .arrival(idx)).map { Array($0.values) } ?? []
                return (created, shouldHold, w)
            }
            connection.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.finish(entry) }
                else if case .cancelled = state { self?.finish(entry) }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, err in
                if done || err != nil { self?.finish(entry) }
            }
            waiters.forEach { $0.resume() }
            if hold { return }
            let delayMs = Int(firstByteDelay.components.seconds * 1000 + firstByteDelay.components.attoseconds / 1_000_000_000_000_000)
            if delayMs > 0 {
                queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    self?.dispatchResponse(for: entry)
                }
            } else {
                dispatchResponse(for: entry)
            }
        }

        private func dispatchResponse(for entry: Entry) {
            if entry.failWith503 {
                let wire = Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                entry.connection.send(content: wire, contentContext: .finalMessage, isComplete: true,
                                      completion: .contentProcessed { [weak self] _ in
                    self?.finish(entry)
                })
                return
            }
            sendHeadersAndStartBody(entry)
        }

        private func sendHeadersAndStartBody(_ entry: Entry) {
            guard !lock.withLock({ stopped || entry.done }) else { return }
            let head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(entry.start)-\(entry.end - 1)/\(payload.count)\r\n" +
                "Content-Length: \(entry.end - entry.start)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\n" +
                "Content-Type: video/x-matroska\r\nConnection: close\r\n\r\n"
            entry.connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    self?.finish(entry)
                    return
                }
                self.lock.withLock {
                    if entry.firstChunkSentAt == nil { entry.firstChunkSentAt = ProcessInfo.processInfo.systemUptime }
                }
                self.sendNextChunk(entry)
            })
        }

        private func sendNextChunk(_ entry: Entry) {
            let chunkSize = Self.chunkSize
            let slice: (Data, Bool)? = lock.withLock {
                guard !stopped, !entry.done else { return nil }
                guard entry.cursor < entry.end else { return (Data(), true) }
                var count = chunkSize
                if entry.index == 0, let limit = holdFirstBodyAfter, !entry.bodyReleased {
                    guard entry.bytesSent < limit else { entry.bodyHeld = true; return nil }
                    count = min(count, limit - entry.bytesSent)
                }
                if entry.nextDue == nil { entry.nextDue = ProcessInfo.processInfo.systemUptime }
                let nextEnd = min(entry.end, entry.cursor + Int64(count))
                let data = payload.subdata(in: Int(entry.cursor)..<Int(nextEnd))
                entry.cursor = nextEnd
                entry.bytesSent += data.count
                return (data, entry.cursor >= entry.end)
            }
            guard let (data, isLast) = slice else { return }
            if data.isEmpty {
                finish(entry)
                return
            }
            let context: NWConnection.ContentContext = isLast ? .finalMessage : .defaultMessage
            entry.connection.send(content: data, contentContext: context, isComplete: true,
                                  completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.lock.withLock {
                    entry.lastChunkSentAt = now
                    entry.chunks.append((at: now, bytes: data.count))
                }
                if error != nil || isLast {
                    self.lock.withLock {
                        if entry.index == 1, let first = self.entries.first {
                            first.bytesSentBeforeTailEnd = first.bytesSent
                        }
                    }
                    self.finish(entry)
                    return
                }
                let (delay, index): (Double, Int) = self.lock.withLock {
                    let interval = Double(data.count) / self.bytesPerSecond
                    if self.catchUpLateChunks {
                        // Rate tests keep the elapsed-time schedule, dropping credit beyond maxBurstBytes.
                        let due = (entry.nextDue ?? now) + interval
                        let earliest = now - Double(Self.maxBurstBytes) / self.bytesPerSecond
                        entry.nextDue = max(due, earliest)
                    } else {
                        // No backlog credit: a late completion moves the schedule forward.
                        entry.nextDue = max(entry.nextDue ?? now, now) + interval
                    }
                    return (max(0, (entry.nextDue ?? now) - now), entry.chunks.count)
                }
                let late = self.chunkLateness?(index) ?? 0
                let delayNs = Int((delay + max(0, late)) * 1_000_000_000)
                self.queue.asyncAfter(deadline: .now() + .nanoseconds(delayNs)) { [weak self] in
                    self?.sendNextChunk(entry)
                }
            })
        }

        private func finish(_ entry: Entry) {
            let waiters: [WaitContinuation] = lock.withLock {
                guard !entry.done else { return [] }
                entry.done = true
                return self.waiters.removeValue(forKey: .close(entry.index)).map { Array($0.values) } ?? []
            }
            entry.timer?.cancel()
            entry.connection.cancel()
            waiters.forEach { $0.resume() }
        }
    }

    /// Loopback server that can gate either headers or body continuation after the first 64 KiB chunk,
    /// allowing exact deterministic ordering assertions without wall-clock sleeps.
    private final class GatedStreamingHost: @unchecked Sendable {
        struct Arrival: Sendable {
            let id: UUID
            let path: String
            let range: String?
        }

        private struct HeldBody {
            let connection: NWConnection
            let remaining: Data
        }

        private struct HeldHeader {
            let connection: NWConnection
            let head: Data
            let body: Data
        }

        private let files: [String: Data]
        private let etags: [String: String]
        private let beforeRegisterHeldBody: (@Sendable (Arrival) -> Void)?
        private let queue = DispatchQueue(label: "Flayer.Tests.GatedStreamingHost")
        private let lock = NSLock()
        private var listener: NWListener?
        private var stopped = false
        private var gateHeaders = false
        private var gateBodyAfterFirstChunk = false
        private var connections: [ObjectIdentifier: NWConnection] = [:]
        private var heldHeaders: [UUID: HeldHeader] = [:]
        private var heldBodies: [UUID: HeldBody] = [:]
        private var releaseAllGeneration = 0
        private var rangesLog: [String] = []
        private let arrivalStream = AsyncStream.makeStream(of: Arrival.self)

        var arrivals: AsyncStream<Arrival> { arrivalStream.stream }
        var arrivedRanges: [String] { lock.withLock { rangesLog } }

        init(files: [String: Data], etags: [String: String],
             beforeRegisterHeldBody: (@Sendable (Arrival) -> Void)? = nil) {
            self.files = files
            self.etags = etags
            self.beforeRegisterHeldBody = beforeRegisterHeldBody
        }

        deinit { stop() }

        func setGateHeaders(_ value: Bool) { lock.withLock { gateHeaders = value } }
        func setGateBodyAfterFirstChunk(_ value: Bool) { lock.withLock { gateBodyAfterFirstChunk = value } }

        func start() async throws -> URL {
            let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
                self?.accept(connection)
            }
            let shouldCancel = lock.withLock { () -> Bool in
                if stopped { return true }
                listener = created
                return false
            }
            if shouldCancel { created.cancel(); throw CancellationError() }
            return URL(string: "http://127.0.0.1:\(port)")!
        }

        func stop() {
            let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
                stopped = true
                let active = listener; listener = nil
                let open = Array(connections.values)
                connections.removeAll()
                heldHeaders.removeAll()
                heldBodies.removeAll()
                arrivalStream.continuation.finish()
                return (active, open)
            }
            active?.cancel()
            open.forEach { $0.cancel() }
        }

        func releaseBody(_ id: UUID, sourceLocation: SourceLocation = #_sourceLocation) {
            let held = lock.withLock { heldBodies.removeValue(forKey: id) }
            guard let held else {
                Issue.record("releaseBody called for unknown or already-released arrival \(id)",
                             sourceLocation: sourceLocation)
                return
            }
            queue.async { [self] in
                sendRemainingAndClose(held.remaining, on: held.connection)
            }
        }

        func releaseAll() {
            let (headers, bodies) = lock.withLock { () -> ([HeldHeader], [HeldBody]) in
                releaseAllGeneration &+= 1
                let h = Array(heldHeaders.values)
                let b = Array(heldBodies.values)
                heldHeaders.removeAll()
                heldBodies.removeAll()
                return (h, b)
            }
            queue.async { [self] in
                for item in headers {
                    sendRemainingAndClose(item.head + item.body, on: item.connection)
                }
                for item in bodies {
                    sendRemainingAndClose(item.remaining, on: item.connection)
                }
            }
        }

        private func accept(_ connection: NWConnection) {
            let key = ObjectIdentifier(connection)
            let isStopped = lock.withLock { () -> Bool in
                if stopped { return true }
                connections[key] = connection
                return false
            }
            if isStopped { connection.cancel(); return }
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
                else if case .failed = state { _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) } }
            }
            connection.start(queue: queue)
            receive(connection, pending: Data())
        }

        private func receive(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, end, error in
                guard let self, error == nil else { connection.cancel(); return }
                let data = pending + (chunk ?? Data())
                if let request = LoopbackHTTPServer.parse(data) {
                    self.handle(request, on: connection)
                } else if !end, data.count < 16 * 1024 {
                    self.receive(connection, pending: data)
                } else {
                    connection.cancel()
                }
            }
        }

        private func handle(_ request: LoopbackHTTPServer.Request, on connection: NWConnection) {
            guard let bytes = files[request.path] else {
                let wire = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                sendRemainingAndClose(wire, on: connection)
                return
            }
            let etag = etags[request.path] ?? "\"v1\""
            let rangeHeader = request.header("range")
            let range = rangeHeader.flatMap { LoopbackHTTPServer.byteRange($0, length: bytes.count) }
            let span = range ?? 0..<bytes.count
            let head = Data(("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(bytes.count)\r\n" +
                             "Content-Length: \(span.count)\r\nAccept-Ranges: bytes\r\nETag: \(etag)\r\n" +
                             "Content-Type: video/x-matroska\r\nConnection: close\r\n\r\n").utf8)
            let body = bytes.subdata(in: span)
            let id = UUID()
            let arrival = Arrival(id: id, path: request.path, range: rangeHeader)
            let (holdHeader, holdBody, generation) = lock.withLock { () -> (Bool, Bool, Int) in
                if let rangeHeader { rangesLog.append(rangeHeader) }
                if gateHeaders {
                    if !stopped {
                        heldHeaders[id] = HeldHeader(connection: connection, head: head, body: body)
                        arrivalStream.continuation.yield(arrival)
                    }
                    return (true, false, releaseAllGeneration)
                }
                return (false, gateBodyAfterFirstChunk && body.count > 64 * 1024, releaseAllGeneration)
            }
            if holdHeader { return }
            if holdBody {
                let first = head + body.prefix(64 * 1024)
                let remaining = Data(body.dropFirst(64 * 1024))
                connection.send(content: first, completion: .contentProcessed { _ in })
                beforeRegisterHeldBody?(arrival)
                let releaseNow: Bool = lock.withLock {
                    if stopped { return false }
                    if releaseAllGeneration != generation { return true }
                    heldBodies[id] = HeldBody(connection: connection, remaining: remaining)
                    arrivalStream.continuation.yield(arrival)
                    return false
                }
                if releaseNow {
                    sendRemainingAndClose(remaining, on: connection)
                    arrivalStream.continuation.yield(arrival)
                }
            } else {
                sendRemainingAndClose(head + body, on: connection)
                arrivalStream.continuation.yield(arrival)
            }
        }

        private func sendRemainingAndClose(_ data: Data, on connection: NWConnection) {
            connection.send(content: data, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// Raw loopback HTTP client that pulls from TCP lazily only when `readExactly` is called
    /// (matching FFmpeg's blocking `recv()` loop so pausing reads genuinely applies TCP backpressure).
    private final class LoopbackStreamClient: @unchecked Sendable {
        private static let sharedQueue = DispatchQueue(label: "Flayer.Tests.LoopbackStreamClient")
        let status: Int
        private let connection: NWConnection
        private let lock = NSLock()
        private var buffer: Data
        private var closed = false

        private init(status: Int, connection: NWConnection, initialBody: Data, initiallyClosed: Bool) {
            self.status = status
            self.connection = connection
            self.buffer = initialBody
            self.closed = initiallyClosed
        }

        static func open(_ url: URL, range: String) async throws -> LoopbackStreamClient {
            guard let host = url.host, let rawPort = url.port, let port = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
                throw URLError(.badURL)
            }
            let connection = try await RemoteCacheWiringTests.connectLoopbackClient(host: host, port: port, on: sharedQueue)
            let path = url.path + (url.query.map { "?\($0)" } ?? "")
            let req = "GET \(path) HTTP/1.1\r\nHost: \(host):\(rawPort)\r\nRange: \(range)\r\nConnection: close\r\n\r\n"
            do {
                try await RemoteCacheWiringTests.sendBytes(Data(req.utf8), on: connection)
            } catch {
                connection.cancel()
                throw error
            }
            var received = Data()
            let separator = Data("\r\n\r\n".utf8)
            while true {
                let (chunk, ended): (Data, Bool) = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, end, error in
                            if let error { continuation.resume(throwing: error) }
                            else if let data, !data.isEmpty { continuation.resume(returning: (data, end)) }
                            else if end { continuation.resume(returning: (Data(), true)) }
                            else { continuation.resume(throwing: URLError(.networkConnectionLost)) }
                        }
                    }
                } onCancel: {
                    connection.cancel()
                }
                if chunk.isEmpty {
                    connection.cancel()
                    throw URLError(.badServerResponse)
                }
                received.append(chunk)
                if let range = received.range(of: separator) {
                    let headString = String(decoding: received[..<range.lowerBound], as: UTF8.self)
                    let status = Int(headString.split(separator: " ").dropFirst().first ?? "") ?? 0
                    let body = Data(received[range.upperBound...])
                    return LoopbackStreamClient(status: status, connection: connection,
                                                initialBody: body, initiallyClosed: ended)
                }
                if ended {
                    connection.cancel()
                    throw URLError(.badServerResponse)
                }
            }
        }

        func readExactly(_ count: Int) async throws -> Data {
            var out = Data()
            out.reserveCapacity(count)
            while out.count < count {
                let chunk = try await readChunk(maxBytes: count - out.count)
                if chunk.isEmpty { throw URLError(.networkConnectionLost) }
                out.append(chunk)
            }
            return out
        }

        func close() {
            lock.withLock { closed = true }
            connection.cancel()
        }

        private func readChunk(maxBytes: Int) async throws -> Data {
            let buffered: Data? = lock.withLock {
                if !buffer.isEmpty {
                    let take = min(maxBytes, buffer.count)
                    let slice = Data(buffer.prefix(take))
                    buffer.removeFirst(take)
                    return slice
                }
                if closed { return Data() }
                return nil
            }
            if let buffered { return buffered }
            let conn = connection
            let (data, ended): (Data, Bool) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: max(1, min(64 * 1024, maxBytes))) { data, _, end, error in
                        if let error { continuation.resume(throwing: error) }
                        else if let data, !data.isEmpty { continuation.resume(returning: (data, end)) }
                        else if end { continuation.resume(returning: (Data(), true)) }
                        else { continuation.resume(throwing: URLError(.networkConnectionLost)) }
                    }
                }
            } onCancel: {
                self.close()
            }
            if ended { lock.withLock { closed = true } }
            return data
        }
    }
}
