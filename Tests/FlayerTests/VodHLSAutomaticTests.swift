import Foundation
import Testing
@testable import Flayer

@Suite("VOD automatic HLS: synthetic manifests only")
@MainActor struct VodHLSAutomaticTests {
    private let origin = URL(string: "https://body.invalid")!
    private var url: URL { origin.appendingPathComponent("synthetic.m3u8") }
    private let boundary = "#EXT-X-DISCONTINUITY\n"
    private func backend() -> VodPlaybackBackend {
        VodPlaybackBackend(databaseURL: nil, enabled: { $0 == .hlsEdits })
    }
    private func body(_ start: Int, _ count: Int) -> String {
        (start..<(start + count)).map { "#EXTINF:10,\n/show/\($0).ts\n" }.joined()
    }
    private func group(_ folder: String = "/ads") -> String {
        "#EXTINF:3,\n\(folder)/x.ts\n#EXTINF:3,\n\(folder)/y.ts\n"
    }
    private func manifest(_ text: String) -> String {
        "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:5\n"
            + text + "#EXT-X-ENDLIST\n"
    }
    private func middle(_ text: String) -> String {
        manifest(body(0, 8) + boundary + text + boundary + body(8, 8))
    }
    private func requireOriginal(_ text: String) throws {
        let r = try backend().previewHLS(Data(text.utf8), at: url)
        #expect(r.disposition != .edited)
        #expect(r.parts.isEmpty)
        #expect(r.skippedSegments == 0)
    }

    @Test func unconfiguredOriginsCanSkipStronglyMarkedShortGroupsOnly() throws {
        let b = backend()
        for folder in ["/ads", "https://ads.synthetic.invalid/clips", "https://break.invalid/advertisements"] {
            let result = try b.previewHLS(Data(middle(group(folder)).utf8), at: url)
            #expect(result.disposition == .edited)
            #expect(result.skippedSegments == 2)
            #expect(result.parts.map(\.firstSequence) == [5, 15])
            #expect(result.parts.map(\.sourceStart) == [0, 86])
            #expect(result.sourceDuration == 166)
            #expect(result.playerTime(for: 83) == 80)
            #expect(result.sourceTime(for: 80) == 86)
            let output = result.parts.map { String(decoding: $0.playlist, as: UTF8.self) }.joined()
            #expect(!output.contains(folder))
            #expect(output.components(separatedBy: "https://body.invalid/show/").count == 17)
        }
        #expect(try b.hlsRules().isEmpty)
    }
    @Test func noCutForOrdinaryScenesMissingBoundsOrAmbiguousTransport() throws {
        for folder in ["/show", "/adventures", "/credits", "https://cdn.invalid/show", "https://cdn.invalid/else"] {
            try requireOriginal(middle(group(folder)))
        }
        try requireOriginal(middle("#EXTINF:3,\n/show/ads.ts\n"))
        try requireOriginal(middle(group().replacingOccurrences(of: "x.ts", with: "x.ts?cut=1")))
        try requireOriginal(middle(group().replacingOccurrences(of: "/ads/x.ts", with: "/show/x.ts")))
        try requireOriginal(middle(group("http://ads.synthetic.invalid/clips")))
        try requireOriginal(middle(group("file:///ads")))
        try requireOriginal(manifest(group() + boundary + body(0, 16)))
        try requireOriginal(manifest(body(0, 16) + boundary + group()))
        try requireOriginal(manifest(body(0, 16) + group()))
        try requireOriginal(manifest(body(0, 15) + boundary + group() + boundary + body(15, 1)))
        try requireOriginal(manifest(body(0, 15) + boundary + group() + boundary + group("/credits")))
        try requireOriginal(manifest(body(0, 15) + boundary + group() + boundary + group("https://cdn.invalid/show")))
    }
    @Test func liveRangesAndKeyChangesRemainUntouched() throws {
        let sample = middle(group())
        try requireOriginal(sample.replacingOccurrences(of: "#EXT-X-ENDLIST", with: ""))
        try requireOriginal(sample.replacingOccurrences(of: "TYPE:VOD", with: "TYPE:EVENT"))
        for tag in ["#EXT-X-KEY:METHOD=NONE", "#EXT-X-KEY:METHOD=AES-128,URI=\"key\"", "#EXT-X-BYTERANGE:16"] {
            try requireOriginal(sample.replacingOccurrences(of: "/ads/x.ts\n", with: "/ads/x.ts\n" + tag + "\n"))
        }
    }
    @Test func aggregateCeilingRejectsAllNotOnlyTheLastGroup() throws {
        let two = manifest(body(0, 4) + boundary + group() + boundary + body(4, 8) + boundary + group() + boundary + body(12, 4))
        let b = backend()
        let bytes = Data(two.utf8)
        let unchanged = try b.previewHLS(bytes, at: url)
        #expect(unchanged.disposition == .ambiguous)
        #expect(unchanged.skippedSegments == 0)
        try b.setHLSAutomaticThresholds(.init(maximumRemovedFraction: 0.08))
        #expect(try b.previewHLS(bytes, at: url).skippedSegments == 4)
        try b.setHLSAutomaticThresholds(.init(maximumGroupSeconds: 5, maximumRemovedFraction: 0.08))
        #expect(try b.previewHLS(bytes, at: url).skippedSegments == 0)
        let long = String(repeating: group(), count: 6)
        try requireOriginal(manifest(body(0, 40) + boundary + long + boundary + body(40, 40)))
    }
    @Test func explicitRuleOwnsItsWholeOriginAndLeaseTracksSettings() throws {
        let b = backend()
        let autoRule = try VodHLSRules.automatic(for: url, thresholds: .init())
        #expect(b.isHLSRuleActive(autoRule))
        #expect(throws: VodPlayerError.invalidRule) { try b.setHLSRules([autoRule]) }
        let explicit = try VodHLSRules(authorizedOrigin: origin, honorTimedCuePairs: true)
        try b.setHLSRules([explicit])
        #expect(!b.isHLSRuleActive(autoRule))
        #expect(b.isHLSRuleActive(explicit))
        #expect(try b.previewHLS(Data(middle(group()).utf8), at: url).disposition == .unchanged)
        let marked = middle("#EXT-X-CUE-OUT:6\n" + group("/show") + "#EXT-X-CUE-IN\n")
        #expect(try b.previewHLS(Data(marked.utf8), at: url).skippedSegments == 2)
        try b.setHLSRules([])
        #expect(!b.isHLSRuleActive(explicit))
        try b.setHLSAutomaticThresholds(.init(maximumGroupSeconds: 4))
        #expect(!b.isHLSRuleActive(autoRule))
        #expect(try b.previewHLS(Data(middle(group()).utf8), at: url).skippedSegments == 0)
    }
    @Test func validatedBoundsAreAlsoEnforcedOnDecode() throws {
        for value in [-1.0, 0.0, 61.0, .nan, .infinity] {
            #expect(throws: VodPlayerError.invalidRule) { try VodHLSAutomaticThresholds(maximumGroupSeconds: value) }
        }
        for value in [-1.0, 0.0, 0.101, .nan, .infinity] {
            #expect(throws: VodPlayerError.invalidRule) { try VodHLSAutomaticThresholds(maximumRemovedFraction: value) }
        }
        let malformed = Data(#"{"maximumGroupSeconds":30,"maximumRemovedFraction":0.99}"#.utf8)
        #expect(throws: VodPlayerError.invalidRule) { try JSONDecoder().decode(VodHLSAutomaticThresholds.self, from: malformed) }
        let standard = try VodHLSAutomaticThresholds()
        #expect(standard.maximumGroupSeconds == 30 && standard.maximumRemovedFraction == 0.05)
        let encoded = try JSONEncoder().encode(standard)
        #expect(try JSONDecoder().decode(VodHLSAutomaticThresholds.self, from: encoded) == standard)
    }
    @Test func thresholdsPersistAlongsideExplicitRulesAndStayPrivateWhenRequested() throws {
        let scratch = try ArtworkTestSupport.scratchFolder("hls-automatic")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let db = scratch.appendingPathComponent("synthetic.sqlite")
        var history = true
        let b = VodPlaybackBackend(databaseURL: db, enabled: { $0 == .hlsEdits }, historyAllowed: { history })
        let saved = try VodHLSAutomaticThresholds(maximumGroupSeconds: 12)
        let other = try VodHLSAutomaticThresholds(maximumGroupSeconds: 2)
        let standard = try VodHLSAutomaticThresholds()
        let rule = try VodHLSRules(authorizedOrigin: origin, exactAdSegmentPaths: ["/ads/x.ts"])
        try b.setHLSRules([rule])
        try b.setHLSAutomaticThresholds(saved)
        history = false
        #expect(try b.hlsAutomaticThresholds() == standard)
        try b.setHLSAutomaticThresholds(other)
        #expect(try b.hlsRules().isEmpty)
        history = true
        #expect(try b.hlsAutomaticThresholds() == saved)
        history = false
        #expect(try b.hlsAutomaticThresholds() == other)
        let fresh = VodPlaybackBackend(databaseURL: db, enabled: { $0 == .hlsEdits })
        #expect(try fresh.hlsAutomaticThresholds() == saved)
        #expect(try fresh.hlsRules() == [rule])
    }
    @Test func validThresholdsRepairAnInvalidRowEvenWhenTheResetValueWasCached() throws {
        let scratch = try ArtworkTestSupport.scratchFolder("hls-repair")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let db = scratch.appendingPathComponent("synthetic.sqlite")
        func open() -> VodPlaybackBackend { .init(databaseURL: db, enabled: { $0 == .hlsEdits }) }
        let b = open()
        let rule = try VodHLSRules(authorizedOrigin: origin, exactAdSegmentPaths: ["/ads/x.ts"])
        try b.setHLSRules([rule])
        try b.setHLSAutomaticThresholds(.init(maximumGroupSeconds: 12))
        let raw = try SQLiteDatabase(path: db.path)
        defer { raw.close() }
        try raw.execute("UPDATE vod_hls_automatic SET max_fraction = 0.99 WHERE id = 1")
        let fresh = open()
        #expect(throws: VodPlayerError.invalidDocument) { try fresh.hlsAutomaticThresholds() }
        let standard = try VodHLSAutomaticThresholds()
        var changes = 0
        fresh.hlsRulesChanged = { changes += 1 }
        try fresh.setHLSAutomaticThresholds(standard)
        #expect(try open().hlsAutomaticThresholds() == standard)
        #expect(try open().hlsRules() == [rule])
        try fresh.setHLSAutomaticThresholds(standard)
        #expect(changes == 1)
        try raw.execute("UPDATE vod_hls_automatic SET max_seconds = 61 WHERE id = 1")
        #expect(throws: VodPlayerError.invalidDocument) { try open().hlsAutomaticThresholds() }
        try fresh.setHLSAutomaticThresholds(standard)
        #expect(try open().hlsAutomaticThresholds() == standard)
        #expect(changes == 2)
    }
    @Test func noEditEventIsGatedAndDoesNotRequireTransport() async throws {
        let b = backend()
        var events: [VodPlayerEvent] = []
        b.onEvent = { events.append($0) }
        var source = MediaSource(url: url, kind: .url)
        source.headers = ["X-Fixture": "synthetic"] // ineligible, no HTTP request
        let lease = try await b.prepareHLS(source)
        #expect(lease == nil)
        #expect(events == [.hlsNotApplied(reason: .unsupported)])
        let disabled = VodPlaybackBackend(databaseURL: nil)
        disabled.onEvent = { events.append($0) }
        #expect(throws: VodPlayerError.disabled) { try disabled.hlsAutomaticThresholds() }
        #expect(throws: VodPlayerError.disabled) { try disabled.setHLSAutomaticThresholds(.init()) }
        #expect(throws: VodPlayerError.disabled) { try disabled.previewHLS(Data(), at: url) }
        let ignored = try await disabled.prepareHLS(source)
        #expect(ignored == nil)
        #expect(events.count == 1)
    }
}
