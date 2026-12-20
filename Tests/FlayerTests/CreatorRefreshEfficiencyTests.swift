import Foundation
import Testing
@testable import Flayer

private let fixtureClock = Date(timeIntervalSince1970: 1_700_000_000)

// Wrap the real AES-GCM store; only an in-memory key and a private temporary folder are used.
private final class CreatorShelfMeter: CreatorShelfBacking, @unchecked Sendable {
    private let base: EncryptedCreatorShelf
    private let lock = NSLock()
    private var calls = 0, bytes = 0, refuseNext = false
    init(_ directory: URL) { base = EncryptedCreatorShelf(directory: directory, key: CreatorTestKey()) }
    func load() throws -> Data? { try base.load() }
    func save(_ data: Data) throws {
        let refuse = lock.withLock { let value = refuseNext; refuseNext = false; return value }
        if refuse { throw CreatorFeedError.storage }
        try base.save(data)
        lock.withLock { calls += 1; bytes += data.count }
    }
    func refuseOneWrite() { lock.withLock { refuseNext = true } }
    var writes: (count: Int, bytes: Int) { lock.withLock { (calls, bytes) } }
}

private actor EfficiencyOrigin: CreatorFeedFetching {
    private var status = 200
    private let body: Data
    private(set) var calls = 0
    init(_ body: String) { self.body = Data(body.utf8) }
    func setStatus(_ status: Int) { self.status = status }
    func fetch(_ req: URLRequest) throws -> CreatorFeedHTTPReply {
        calls += 1
        return CreatorFeedHTTPReply(status: status, data: status == 200 ? body : Data(),
                                    finalURL: try #require(req.url))
    }
}

@Suite("Creator refresh work bounds") struct CreatorRefreshEfficiencyTests {
    private let metrics = ProcessInfo.processInfo.environment["FLAYER_TEST_CREATOR_METRICS"] == "1"

    @Test func repeatedFailuresWriteOnlyHealthTransitionsAndSurviveColdReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("creator-efficiency-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = CreatorShelfMeter(directory)
        let rows = (0..<(metrics ? 128 : 2)).map { i in
            "<item><guid isPermaLink='false'>entry-\(i)</guid><title>Entry \(i)</title><link>/original/\(i)</link></item>"
        }.joined()
        let origin = EfficiencyOrigin("<rss><channel>\(rows)</channel></rss>")
        func store() -> CreatorSubscriptionStore {
            CreatorSubscriptionStore(backing: db, http: origin, now: { fixtureClock }, enabled: { 1 })
        }
        let initial = store()
        let id = try await initial.subscribe("https://owner.invalid/feed")
        _ = try await initial.refresh(id)
        if metrics {
            // Realistic sized shelf; controls and fixtures never connect to the network.
            for i in 1..<8 {
                let other = try await initial.subscribe("https://owner.invalid/\(i)/feed")
                _ = try await initial.refresh(other)
            }
        }
        let cached = try await initial.items(for: id)
        let first = try #require(cached.first)
        try await initial.setItemRead(true, feed: id, item: first.id)
        await origin.setStatus(503)
        let start = db.writes
        await #expect(throws: CreatorFeedError.httpFailure) { try await initial.refresh(id) }
        #expect(db.writes.count == start.count + 1)
        let recorded = db.writes
        let cold = store() // a clean reader must see the first recorded error
        #expect(try await cold.sourceStatus(id).lastError == .httpFailure)
        let attempts = 8, beforeRequests = await origin.calls
        let then = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<attempts {
            await #expect(throws: CreatorFeedError.httpFailure) { try await cold.refresh(id) }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - then) / 1_000_000
        let repeated = db.writes
        if metrics {
            print("CREATOR_RETRY_METRIC attempts=\(attempts) duplicate_writes=\(repeated.count-recorded.count) plaintext_bytes_to_real_encrypted_backing=\(repeated.bytes-recorded.bytes) elapsed_ms=\(elapsed)")
        }
        #expect(repeated.count == recorded.count)
        #expect(await origin.calls == beforeRequests + attempts)
        // A state transition must still be written; failed commits cannot advance the in-memory state.
        await origin.setStatus(404); db.refuseOneWrite()
        await #expect(throws: CreatorFeedError.storage) { try await cold.refresh(id) }
        #expect(try await cold.sourceStatus(id).lastError == .httpFailure)
        await #expect(throws: CreatorFeedError.missing) { try await cold.refresh(id) }
        let missing = db.writes.count
        #expect(missing == repeated.count + 1)
        await #expect(throws: CreatorFeedError.missing) { try await cold.refresh(id) }
        #expect(db.writes.count == missing)
        await origin.setStatus(403)
        await #expect(throws: CreatorFeedError.accessDenied) { try await cold.refresh(id) }
        #expect(db.writes.count == missing + 1)
        let denied = store()
        #expect(try await denied.sourceStatus(id).lastError == .accessDenied)
        #expect(try await denied.items(for: id).first?.isRead == true)
        await origin.setStatus(200); _ = try await denied.refresh(id)
        let recovered = store()
        #expect(try await recovered.sourceStatus(id).lastError == nil)
        #expect(try await recovered.items(for: id).map(\.id) == cached.map(\.id))
    }

    @Test func equalAccessErrorStillDropsAStagedCandidate() async throws {
        struct Shelf: Encodable {
            var version = 1
            var creators: [CreatorSubscriptionStore.Creator] = []
            let feeds: [CreatorSubscriptionStore.Feed]
        }
        // A restored v1 shelf could already record denial and still have a review snapshot.
        let db = CreatorTestBacking(), url = URL(string: "https://owner.invalid/feed")!, id = UUID()
        var feed = CreatorSubscriptionStore.Feed(id: id, name: "Fixture", url: url)
        feed.health = CreatorSourceHealth(lastError: .accessDenied)
        feed.staged = CreatorStagedReplacement(id: UUID(), address: url, items: [], discovered: fixtureClock)
        try db.save(JSONEncoder().encode(Shelf(feeds: [feed])))
        let origin = EfficiencyOrigin("")
        await origin.setStatus(403)
        func store() -> CreatorSubscriptionStore {
            CreatorSubscriptionStore(backing: db, http: origin, now: { fixtureClock }, enabled: { 1 })
        }
        let initial = store()
        #expect(try await initial.replacementCandidate(for: id) != nil)
        await #expect(throws: CreatorFeedError.accessDenied) { try await initial.refresh(id) }
        #expect(try await store().replacementCandidate(for: id) == nil)
        #expect(db.io[1] == 2)
        await #expect(throws: CreatorFeedError.accessDenied) { try await initial.refresh(id) }
        #expect(db.io[1] == 2)
    }

    @Test func stableIDsRemainByteIdenticalToKnownShelfKeys() {
        // Do not normalize Unicode or change the encoding: old read flags and recovered lanes use these IDs.
        let vectors = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("id:first", "8061a0a76db98fde71b1d175da9d1a970c1df66238899d2663218b34d4c51b7f"),
            ("url:https://x.invalid/%E7%8C%AB", "46666cf022ae26eb4d7a135f250f223c0a41bf951ea2cd0d9e9bddff2d498eee"),
            ("id:e\u{301}", "e18d7b871bef11b340942fd681ab18dab1f3b337722466c9bd9dcabf428a6d64"),
            ("id:\u{e9}", "71b40e914034d687a77406f96af1c309c528b40ed55445808e8a8bc49ec82501")
        ]
        for (input, expected) in vectors { #expect(CreatorFeedInput.hash(input) == expected) }
    }

    @Test func rssDatesPreserveOffsetsMissingFieldsAndFractionalInstants() throws {
        let cases = ["Wed, 02 Oct 2002 13:00:00 GMT", "02 Oct 2002 15:00:00 +0200",
                     "Wed, 02 Oct 2002 06:00 -0700", "2002-10-02T13:00:00.250Z", "not a date",
                     "2002-10-02T13:00:00Z", "Wed, 02 Oct 2002 22:30:00 +0930"]
        let date = try #require(ISO8601DateFormatter().date(from: "2002-10-02T13:00:00Z"))
        let expected: [Date?] = [date, date, date, date.addingTimeInterval(0.25), nil, date, date]
        let count = metrics ? 512 : 28
        let doc = Data(("<rss><channel>" + (0..<count).map { i in
            "<item><guid isPermaLink='false'>\(i)</guid><link>/\(i)</link><title>Fixture</title><pubDate>\(cases[i % cases.count])</pubDate></item>"
        }.joined() + "</channel></rss>").utf8)
        let want = (0..<count).map { expected[$0 % cases.count] }
        var samples = [Double]()
        for _ in 0..<(metrics ? 6 : 1) {
            let t = DispatchTime.now().uptimeNanoseconds
            let items = try CreatorFeedXML.parse(doc, source: URL(string: "https://owner.invalid/rss")!)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000)
            #expect(items.map(\.date) == want)
        }
        if metrics {
            let warm = samples.dropFirst().sorted()
            print("CREATOR_RSS_METRIC items=\(count) feed_bytes=\(doc.count) measured_warm_runs=\(warm.count) median_ms=\(warm[warm.count / 2]) all_warm_ms=\(Array(warm))")
        }
    }
}
