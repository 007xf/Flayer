import Foundation
import Testing
@testable import Flayer

private actor BoundedTranslationFixture: SubtitleBatchTranslating {
    nonisolated let batchLimits: SubtitleBatchLimits? = .init(maximumCues: 1)
    nonisolated let maximumConcurrentBatches = 2
    var running = 0, peak = 0
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String { "ok" }
    func translateBatch(_ lines: [String], before: [String], after: [String],
                        sourceLanguage: String, targetLanguage: String) async throws -> SubtitleBatchResult {
        running += 1; peak = max(peak, running); defer { running -= 1 }
        try await Task.sleep(for: .milliseconds(lines.first?.hasSuffix("d") == true ? 35 : 10))
        return .init(outputs: lines.map { "Translated " + $0 }, failure: nil)
    }
}

@Suite struct SubtitleBackendResourceTests {
    @Test func concurrencyIsBoundedAndOriginalCueOrderSurvives() async throws {
        let names = ["a", "b", "c", "d", "e", "f", "g", "h"]
        let source = names.enumerated().map { "\($0.offset+1)\n00:00:01,000 --> 00:00:03,000\nLine \($0.element)\n" }.joined(separator: "\n")
        let f = BoundedTranslationFixture()
        let r = try await SubtitleTranslationService.translate(text: source, format: .srt, targetLanguage: "fr", mode: .translatedOnly, using: f)
        #expect(await f.peak == 2)
        #expect(r.text == source.replacingOccurrences(of: "Line ", with: "Translated Line "))
    }

    @Test func temporaryCapabilityFailureDoesNotPoisonTheNextJob() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("fake-whisper")
        func write(_ text: String) throws {
            try text.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        try write("#!/bin/sh\nexit 1\n")
        let t = WhisperCLITranscriber(modelURL: dir.appendingPathComponent("synthetic-unused.bin"), executableURL: tool,
                                      ffmpegURL: URL(fileURLWithPath: "/usr/bin/true"))
        #expect(try await !t.fullJSONCapability())
        try write("#!/bin/sh\necho --output-json-full\n")
        #expect(try await t.fullJSONCapability())
    }

    @Test func manyShortChildrenReapOnBothPathsWithFinalOutput() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let r = try await BackendProcess.run(executable: URL(fileURLWithPath: "/bin/echo"),
                        arguments: ["fixture-\(i)"], timeout: 3, killProcessGroup: i.isMultiple(of: 2))
                    #expect(r.status == 0 && r.stdout == Data("fixture-\(i)\n".utf8))
                }
            }
            try await group.waitForAll()
        }
    }
}
