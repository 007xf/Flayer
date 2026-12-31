import Foundation
import os
import Testing
@testable import Flayer

/// Real range-run accounting with an injected origin and monotonic clock. The
/// next origin block is released only by the test; neither a socket nor a wall
/// clock delay is involved.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct RemoteCacheStreamRunQuietSpeedTests {
    private static let mib = 1 << 20
    private final class Time: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: 100.0)
        func now() -> Double { value.withLock { $0 } }
        func set(_ value: Double) { self.value.withLock { $0 = value } }
    }

    private actor Feeder {
        private var queue: [Data] = []
        private var waiter: CheckedContinuation<Data?, Error>?
        private var ended = false

        func push(_ bytes: Data) {
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: bytes)
            } else { queue.append(bytes) }
        }
        func next() async throws -> Data? {
            if !queue.isEmpty { return queue.removeFirst() }
            guard !ended else { return nil }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled || ended { continuation.resume(throwing: CancellationError()) }
                    else { waiter = continuation }
                }
            } onCancel: { Task { await self.finish() } }
        }
        func finish() {
            ended = true
            if let waiter { self.waiter = nil; waiter.resume(throwing: CancellationError()) }
        }
    }

    private final class Rig: Sendable {
        let root: URL
        let total: Int64 = 16 * Int64(RemoteCacheStreamRunQuietSpeedTests.mib)
        let url = URL(string: "https://media.invalid/时轨之门.mkv")!
        let time = Time()
        let feeder = Feeder()
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let fetcher: RemoteRangeFetcher

        init() {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("idle2-speed-\(UUID())", isDirectory: true)
            let store = RemoteByteStore(root: root, capacity: 32 * Int64(RemoteCacheStreamRunQuietSpeedTests.mib), blockSize: Int64(RemoteCacheStreamRunQuietSpeedTests.mib),
                                        minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
            let identity = RemoteCacheIdentity.directURL(url, totalLength: total, validator: .etag("\"quiet-v1\""))
            let feeder = feeder, time = time, requests = requests, total = total
            fetcher = RemoteRangeFetcher(identity: identity, store: store, clock: { time.now() },
                transport: .init(send: { request in
                    let range = try #require(request.value(forHTTPHeaderField: "Range"))
                    requests.withLock { $0.append(range) }
                    let start = try #require(Int64(range.dropFirst(6).prefix(while: { $0 != "-" })))
                    let target = try #require(request.url)
                    let response = try #require(HTTPURLResponse(url: target, statusCode: 206, httpVersion: nil, headerFields: [
                        "Content-Range": "bytes \(start)-\(total - 1)/\(total)",
                        "Content-Length": "\(total - start)", "ETag": "\"quiet-v1\"",
                        "Content-Type": "video/x-matroska"
                    ]))
                    return RemoteCacheHTTPExchange(response: response, next: { try await feeder.next() },
                                                   cancel: { Task { await feeder.finish() } })
                }), graceDuration: .zero)
        }

        func reader(_ meter: URL, offset: Int64 = 0) async throws -> UUID {
            let registration = UUID()
            await fetcher.registerReadMeter(registration, for: meter)
            let reader = await fetcher.beginReader(upstream: .init(url: url), priority: .player,
                                                   persistent: false, registrationID: registration)
            _ = try await fetcher.open(reader, method: "GET", rangeHeader: "bytes=\(offset)-", range: offset..<total)
            return reader
        }

        func drain(_ reader: UUID, count: Int) async throws {
            var got = 0
            while got < count {
                let piece = try #require(try await fetcher.read(reader))
                got += piece.count
            }
            try #require(got == count)
        }

        func deliver(at instant: Double, to readers: [UUID]) async throws {
            time.set(instant)
            await feeder.push(Data(repeating: 47, count: RemoteCacheStreamRunQuietSpeedTests.mib))
            for r in readers { try await drain(r, count: RemoteCacheStreamRunQuietSpeedTests.mib) }
        }

        func close(_ readers: [UUID]) async {
            await feeder.finish()
            for reader in readers { await fetcher.endReader(reader) }
            await fetcher.unregister()
        }
    }

    @Test func longQuietBlocksCountOverTheWholeWindowAndHaveTheCorrectMean() async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let meter = URL(string: "https://meter.invalid/one")!
        let reader = try await rig.reader(meter)
        do {
            var readings: [Double] = [], maximum = 0.0
            let limit = Double(Self.mib) / 4
            // Four complete ten-second intervals, beginning with a long wait
            // after the request was marked started. Sample the immediate block
            // edge repeatedly as well as at regular integer seconds.
            for n in 1...4 {
                let arrival = 100 + Double(n * 10)
                try await rig.deliver(at: arrival, to: [reader])
                for tenth in [0.0, 0.01, 0.075, 0.125, 0.5, 0.99] {
                    rig.time.set(arrival + tenth)
                    let scoped = await rig.fetcher.readMeasurement(for: meter), global = await rig.fetcher.speed()
                    maximum = max(maximum, max(scoped.bytesPerSecond, global))
                    if tenth == 0 { readings.append(scoped.bytesPerSecond) }
                    #expect(abs(scoped.bytesPerSecond - limit) < 1, "known quiet spell: block \(n), age \(tenth)")
                    #expect(abs(global - scoped.bytesPerSecond) < 1)
                    #expect(scoped.waitingSince == arrival)
                }
                for second in 1...9 {
                    rig.time.set(arrival + Double(second))
                    let value = await rig.fetcher.readMeasurement(for: meter)
                    readings.append(value.bytesPerSecond)
                    #expect(abs(value.bytesPerSecond - (second < 4 ? limit : 0)) < 1)
                    #expect(value.waitingSince == arrival)
                }
            }
            let mean = readings.reduce(0, +) / Double(readings.count)
            print("idle2 D burst maximum=\(maximum), expected=\(limit), mean=\(mean), true=\(Double(Self.mib)/10)")
            #expect(readings.count == 40)
            #expect(abs(mean - Double(Self.mib)/10) < 1)
            #expect(maximum <= limit + 1)
            #expect(rig.requests.withLock { $0.count } == 1)
        } catch { await rig.close([reader]); throw error }
        await rig.close([reader])
    }

    @Test(arguments: [0.2, 26.0])
    func aFreshFirstByteKeepsItsRampButAnExpiredStartDoesNot(delay: Double) async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let meter = URL(string: "https://meter.invalid/first")!
        let reader = try await rig.reader(meter)
        do {
            rig.time.set(100 + delay / 2)
            let before = await rig.fetcher.readMeasurement(for: meter)
            #expect(before.bytesPerSecond == 0 && before.waitingSince == 100)
            try await rig.deliver(at: 100 + delay, to: [reader])
            // Sample at an exact fresh/expired boundary and well inside the first second.
            let atArrival = await rig.fetcher.readMeasurement(for: meter)
            let expected = Double(Self.mib) / min(4, delay)
            print("idle2 D first delay=\(delay) B/s=\(atArrival.bytesPerSecond), expected=\(expected)")
            #expect(abs(atArrival.bytesPerSecond - expected) < 1)
            #expect(abs(await rig.fetcher.speed() - expected) < 1)
            #expect(atArrival.waitingSince == 100 + delay)
            rig.time.set(100 + delay + 0.01)
            let after = await rig.fetcher.readMeasurement(for: meter)
            #expect(abs(after.bytesPerSecond - Double(Self.mib) / min(4, delay + 0.01)) < 1)
            rig.time.set(104 + delay)
            #expect(await rig.fetcher.readMeasurement(for: meter).bytesPerSecond == 0)
        } catch { await rig.close([reader]); throw error }
        await rig.close([reader])
    }

    @Test func sharedPlayersAndLateJoiningReaderDoNotAmplifyTheSameOriginBlock() async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let one = URL(string: "https://meter.invalid/one")!, two = URL(string: "https://meter.invalid/two")!
        let late = URL(string: "https://meter.invalid/late")!
        let r1 = try await rig.reader(one)
        var readers = [r1]
        do {
            let r2 = try await rig.reader(two); readers.append(r2)
            try await rig.deliver(at: 100.2, to: readers)
            #expect(abs(await rig.fetcher.readMeasurement(for: one).bytesPerSecond - Double(Self.mib) / 0.2) < 1)
            #expect(abs(await rig.fetcher.readMeasurement(for: two).bytesPerSecond - Double(Self.mib) / 0.2) < 1)
            rig.time.set(109.9)
            let newcomer = try await rig.reader(late, offset: Int64(Self.mib))
            readers.append(newcomer)
            let joined = await rig.fetcher.readMeasurement(for: late)
            #expect(joined.bytesPerSecond == 0, "must not inherit previously received bytes")
            #expect(joined.waitingSince == 109.9, "the late reader did not wait before it joined")
            try await rig.deliver(at: 110, to: readers)
            let limit = Double(Self.mib) / 4
            for age in [0.0, 0.01, 0.5, 1.0, 3.99, 4.0] {
                rig.time.set(110 + age)
                for meter in [one, two, late] {
                    let sample = await rig.fetcher.readMeasurement(for: meter)
                    #expect(abs(sample.bytesPerSecond - (age < 4 ? limit : 0)) < 1, "shared meter \(meter.lastPathComponent), age \(age)")
                    #expect(sample.waitingSince == 110)
                }
                #expect(abs(await rig.fetcher.speed() - (age < 4 ? limit : 0)) < 1, "global origin is credited exactly once")
            }
            print("idle2 D shared players origin requests=\(rig.requests.withLock { $0.count })")
            #expect(rig.requests.withLock { $0.count } == 1, "all registrations join one actual transfer")
        } catch { await rig.close(readers); throw error }
        await rig.close(readers)
    }
}
