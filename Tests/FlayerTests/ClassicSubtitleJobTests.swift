import Foundation
import Testing
@testable import Flayer

/// Deterministic, cancellation-insensitive transport: tests release each late response explicitly.
@MainActor private final class SubtitleReviewGate {
    private var held: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    func block() async {
        await withCheckedContinuation { c in
            held = c
            observer?.resume(); observer = nil
        }
    }
    func waitForRequest() async {
        if held == nil { await withCheckedContinuation { observer = $0 } }
    }
    func release() { held?.resume(); held = nil }
}

@MainActor private final class ClassicJobFixture {
    let controller = SubtitleController()
    var media = 0
    var cache: UUID?
    var notices: [String] = []
    lazy var jobs = ClassicSubtitleJobs(subtitles: controller,
        mediaGeneration: { [unowned self] in self.media }, cacheGeneration: { [unowned self] in self.cache })
    func set(_ text: String) {
        controller.load(document: SubtitleDocument(format: .srt, cues: [
            SubtitleCue(start: 1, end: 3, text: text)
        ]))
    }
    func request(_ result: String, delayed gate: SubtitleReviewGate? = nil,
                 fail: Bool = false) -> Task<Void, Never> {
        jobs.translate(using: { _ in
            if let gate { await gate.block() }
            if fail { throw CocoaError(.fileReadUnknown) }
            return [result]
        }, applied: { self.notices.append("applied") }, failed: { _ in self.notices.append("failed") })
    }
}

@MainActor @Suite struct ClassicSubtitleJobTests {
    @Test func switchedTrackInsideSameMovieRejectsOldSuccessAndOldFailure() async {
        for fail in [false, true] {
            let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
            fix.set("original")
            let old = fix.request("obsolete", delayed: gate, fail: fail)
            await gate.waitForRequest()
            fix.controller.selectEmbeddedTrack(index: 1)
            fix.controller.selectEmbeddedTrack(index: 0)
            gate.release(); await old.value
            #expect(fix.controller.cues.map(\.text) == ["original"])
            #expect(fix.notices.isEmpty)
        }
    }

    @Test func sameURLRoundTripCannotReceiveOldTranslation() async {
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        fix.set("A")
        let old = fix.request("result from first A", delayed: gate)
        await gate.waitForRequest()
        fix.media += 1 // B
        fix.media += 1 // A again, without relying on URL/document inequality
        gate.release(); await old.value
        #expect(fix.controller.cues.map(\.text) == ["A"])
        #expect(fix.notices.isEmpty)
    }

    @Test func newerManualTranslationWinsAndKeepsOriginalInput() async {
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        fix.set("cue")
        let old = fix.request("old result", delayed: gate)
        await gate.waitForRequest()
        await fix.request("new result").value
        gate.release(); await old.value
        #expect(fix.controller.cues.map(\.text) == ["new result"])
        #expect(fix.notices == ["applied"])
    }

    @Test func pendingDebounceNeverTranslatesEditedReplacement() async {
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        fix.set("first")
        var sent: [[String]] = []
        let pending = fix.jobs.translate(after: { await gate.block() }, using: { input in
            sent.append(input); return input
        }, applied: { fix.notices.append("applied") }, failed: { _ in fix.notices.append("failed") })
        await gate.waitForRequest()
        fix.set("replacement")
        gate.release(); await pending.value
        #expect(sent.isEmpty)
        #expect(fix.controller.cues.map(\.text) == ["replacement"])
        #expect(fix.notices.isEmpty)
    }

    @Test func manualActionSupersedesPendingDebounce() async {
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        fix.set("input")
        var automaticRequests = 0
        let old = fix.jobs.translate(after: { await gate.block() }, using: { input in
            automaticRequests += 1; return input
        }, applied: {}, failed: { _ in fix.notices.append("failed") })
        await gate.waitForRequest()
        await fix.request("manual").value
        gate.release(); await old.value
        #expect(automaticRequests == 0)
        #expect(fix.controller.cues.map(\.text) == ["manual"])
        #expect(fix.notices == ["applied"])
    }

    @Test func successfulTranslationPreservesDocumentMetadataTimingAndComments() async throws {
        let fix = ClassicJobFixture()
        var comment = SubtitleCue(start: 1, end: 2, text: "direction")
        comment.isComment = true
        var source = SubtitleDocument(format: .ass, cues: [
            SubtitleCue(start: 4, end: 6, text: "second", styleName: "spoken"), comment,
            SubtitleCue(start: 1, end: 3, text: "first")], styles: [.fallback])
        source.title = "fixture title"; source.scriptInfo = ["key": "value"]; source.playResY = 720
        let url = URL(fileURLWithPath: "/synthetic/example.ass")
        fix.controller.load(document: source, sourceURL: url)
        fix.controller.update(time: 1.5)
        let before = fix.controller.documentRevision
        await fix.jobs.translate(using: { original in
            #expect(original == ["first", "second"]); return ["一", "二"]
        }, applied: { fix.notices.append("ok") }, failed: { _ in fix.notices.append("error") }).value
        let doc = try #require(fix.controller.document)
        #expect(fix.notices == ["ok"])
        #expect(fix.controller.documentRevision == before + 1)
        #expect(fix.controller.externalURL == url)
        #expect(fix.controller.currentText == "一")
        #expect(doc.cues.map(\.text) == ["二", "direction", "一"])
        #expect(doc.title == source.title && doc.scriptInfo == source.scriptInfo && doc.playResY == 720)
        #expect(fix.controller.rawCue(at: 4.5)?.styleName == "spoken")
        #expect(doc.cues.map(\.start) == source.cues.map(\.start))
    }

    @Test func partialResultOrExplicitCancelDoesNotPublish() async {
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        fix.set("unchanged")
        let revision = fix.controller.documentRevision
        await fix.jobs.translate(using: { _ in [] }, applied: { fix.notices.append("wrong") },
            failed: { _ in fix.notices.append("wrongCount") }).value
        let old = fix.request("cancelled", delayed: gate)
        await gate.waitForRequest(); fix.jobs.cancel(); gate.release(); await old.value
        #expect(fix.notices == ["wrongCount"])
        #expect(fix.controller.documentRevision == revision)
        #expect(fix.controller.cues.map(\.text) == ["unchanged"])
    }

    @Test func searchFinishingAfterMediaChangeNeverOpensChooser() async {
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        var events: [String] = []
        let request = fix.jobs.selectAndDownload(search: { await gate.block(); return [1] },
            choose: { events.append("chooser"); return $0.first },
            noResults: { events.append("empty") }, downloading: { _ in events.append("start") },
            fetch: { _ in events.append("fetch"); return Data() },
            install: { _,_ in events.append("install") }, failed: { _ in events.append("failed") })
        await gate.waitForRequest()
        fix.media += 1
        gate.release(); await request.value
        #expect(events.isEmpty)
    }

    @Test func modalSelectionRechecksContextBeforeRequest() async {
        let fix = ClassicJobFixture()
        var requests = 0
        await fix.jobs.selectAndDownload(search: { [1] },
            choose: { choices in fix.set("other track"); return choices.first },
            noResults: {}, downloading: { _ in requests += 1 },
            fetch: { _ in requests += 1; return Data() },
            install: { _,_ in requests += 1 }, failed: { _ in requests += 1 }).value
        #expect(requests == 0)
    }

    @Test func lateSelectedDownloadNeverRecreatesClearedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        var events: [String] = []
        let job = fix.jobs.selectAndDownload(search: { ["picked"] }, choose: { $0.first },
            noResults: {}, downloading: { _ in events.append("downloading") },
            fetch: { _ in await gate.block(); return Data("bytes".utf8) },
            install: { _, data in try data.write(to: root); events.append("written") },
            failed: { _ in events.append("failed") })
        await gate.waitForRequest()
        fix.cache = UUID()
        gate.release(); await job.value
        #expect(events == ["downloading"])
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func directURLDownloadRequiresOriginalDocAtWriteBoundary() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let fix = ClassicJobFixture(), gate = SubtitleReviewGate()
        let url = URL(fileURLWithPath: "/synthetic/same.srt")
        let d = SubtitleDocument(format: .srt, cues: [SubtitleCue(start: 1, end: 3, text: "same")])
        fix.controller.load(document: d, sourceURL: url)
        let job = fix.jobs.download(fetch: { await gate.block(); return Data([1]) },
            install: { try $0.write(to: file) }, failed: { _ in fix.notices.append("failed") })
        await gate.waitForRequest(); fix.controller.load(document: d, sourceURL: url)
        gate.release(); await job.value
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await fix.jobs.download(fetch: { Data([2]) }, install: { try $0.write(to: file) },
                                failed: { _ in fix.notices.append("failed") }).value
        #expect(try Data(contentsOf: file) == Data([2]))
        #expect(fix.notices.isEmpty)
    }
}
