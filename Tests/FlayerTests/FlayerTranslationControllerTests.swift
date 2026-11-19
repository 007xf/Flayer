import Foundation
import CryptoKit
import Testing
@testable import Flayer

private actor JobTestTranslator: SubtitleTextTranslating {
    private(set) var requests: [String] = []
    let delay: UInt64
    let response: String
    init(response: String = "你好", delay: UInt64 = 0) { self.response = response; self.delay = delay }
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        requests.append(text)
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        return response
    }
}
private struct JobFailTranslator: SubtitleTextTranslating {
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String { throw SubtitleTranslationError.http(401) }
}
private final class JobMemoryCredentials: TranslationCredentialStoring {
    var values: [String: String] = [:]
    func token(for account: String) throws -> String? { values[account] }
    func setToken(_ token: String?, for account: String) throws { values[account] = token }
}

@Suite("Flayer translation contract jobs", .serialized)
@MainActor
struct FlayerTranslationControllerTests {
    @Test func fileJobExportsAndAutoLoadsWithoutChangingSource() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("01 原字幕.ass")
        let data = Data(ass.utf8)
        try data.write(to: source)
        let model = FlayerPlayerModel()
        var loaded: URL?
        let controller = FlayerTranslationController(model: model,
            configuration: .init(persistentCacheEnabled: false),
            loadOutput: { loaded = $0 }, mediaIdentity: { "movie-A" })
        controller.translatorFactory = { _, _, _ in JobTestTranslator() }
        let id = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual)
        let job = try await finished(id, model: model)
        guard case .finished(let output) = job.state else { Issue.record("Job did not finish"); return }
        #expect(output.lastPathComponent == "01 原字幕.zh-Hans.双语.ass")
        #expect(loaded == output)
        #expect(try Data(contentsOf: source) == data)
        let exported = try String(contentsOf: output, encoding: .utf8)
        #expect(exported.contains("{\\pos(160,90)}Hello"))
        #expect(exported.contains("\\N{\\rMain}{\\pos(160,90)}你好"))
        #expect(job.completedSegments == 1 && job.totalSegments == 1)
        let second = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual)
        let repeated = try await finished(second, model: model)
        guard case .finished(let output2) = repeated.state else { Issue.record("Repeated job failed"); return }
        #expect(output2 != output)
        #expect(output2.lastPathComponent.contains(".2.ass"))
    }

    @Test func waitForTranslationReturnsOnlyAfterTheJobHasEnded() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("05 wait.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: source, atomically: true, encoding: .utf8)
        let model = FlayerPlayerModel()
        let controller = FlayerTranslationController(model: model, configuration: .init(persistentCacheEnabled: false))
        controller.translatorFactory = { _, _, _ in JobTestTranslator(delay: 150_000_000) }
        let id = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        await controller.waitForTranslation(id)
        let job = try #require(model.translationJobs.first { $0.id == id })
        guard case .finished = job.state else { Issue.record("The wait returned before the job ended: \(job.state)"); return }
        await controller.waitForTranslation(id)  // an ended job returns at once
        await controller.waitForTranslation(UUID())  // so does an unknown one
    }

    @Test func embeddedTrackExportsBeforeTranslationAndRejectsBitmapChoice() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("02 embedded.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: source, atomically: true, encoding: .utf8)
        let model = FlayerPlayerModel()
        var exportedTrack: FlayerTrackID?
        let controller = FlayerTranslationController(model: model,
            configuration: .init(outputDirectory: folder, persistentCacheEnabled: false),
            exportTrack: { exportedTrack = $0; return source })
        controller.translatorFactory = { _, _, _ in JobTestTranslator() }
        let track = FlayerTrackID(kind: .subtitle, raw: "7")
        let id = try controller.startTranslation(track: track, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .translatedOnly)
        let job = try await finished(id, model: model)
        #expect(exportedTrack == track)
        guard case .finished = job.state else { Issue.record("Embedded job did not finish"); return }
        #expect(throws: FlayerError.self) {
            try controller.startTranslation(track: .init(kind: .audio, raw: "1"), sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        }
    }

    @Test func cancelAndMediaSwitchNeverAutoLoadOldOutput() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("03 source.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: source, atomically: true, encoding: .utf8)
        let model = FlayerPlayerModel()
        var current = "A", loadCount = 0
        let controller = FlayerTranslationController(model: model,
            configuration: .init(persistentCacheEnabled: false), loadOutput: { _ in loadCount += 1 }, mediaIdentity: { current })
        controller.translatorFactory = { _, _, _ in JobTestTranslator(delay: 100_000_000) }
        let cancelled = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        controller.cancelTranslation(cancelled)
        _ = try await finished(cancelled, model: model)
        #expect(model.translationJobs.first?.state == .cancelled)
        let switched = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        current = "B"
        let job = try await finished(switched, model: model)
        #expect(loadCount == 0)
        #expect(job.warnings.contains { $0.contains("播放媒体已切换") })
    }

    @Test func authFailureAndInvalidAppleSourceMapToChineseContractErrors() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("04 source.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nSecret subtitle\n".write(to: source, atomically: true, encoding: .utf8)
        let model = FlayerPlayerModel()
        let controller = FlayerTranslationController(model: model, configuration: .init(persistentCacheEnabled: false))
        controller.translatorFactory = { _, _, _ in JobFailTranslator() }
        let id = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        let job = try await finished(id, model: model)
        guard case .failed(let error) = job.state else { Issue.record("401 must fail"); return }
        #expect(error.category == .translationAuth)
        #expect(!error.message.contains("Secret"))
        #expect(error.recoveries == [.openSettings(.translation)])
        #expect(throws: FlayerError.self) {
            try controller.startTranslation(source: source, sourceLanguage: "auto", targetLanguage: "zh", engine: .apple, mode: .bilingual)
        }
        #expect(await controller.appleLanguageStatus(source: "auto", target: "zh") == .unsupported)
    }

    @Test func wholeCueContextPreservesTagsAndAddsRequestedLayout() async throws {
        let translator = JobTestTranslator(response: "你好世界")
        let source = "[Events]\nDialogue: 0,0:00:00.00,0:00:02.00,Main,,0,0,0,,{\\i1}Hello {\\i0}world\n"
        let result = try await SubtitleTranslationService.translate(text: source, format: .ass, targetLanguage: "zh",
            options: .init(translateWholeCue: true, translatedPosition: .above, translatedScale: 0.8, translatedColorRGBA: 0x00FF00FF), using: translator)
        #expect(await translator.requests == ["Hello world"])
        #expect(result.text.contains("\\fscx80.000\\fscy80.000"))
        #expect(result.text.contains("\\1c&H00FF00&"))
        #expect(result.text.hasSuffix("\\N{\\rMain}{\\i1}Hello {\\i0}world\n"))
        #expect(result.warnings.contains { $0.contains("按整句翻译") })
        #expect(result.text.components(separatedBy: "{\\i1}").count == 3)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-B4-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func finished(_ id: UUID, model: FlayerPlayerModel) async throws -> FlayerTranslationJob {
        for _ in 0..<200 {
            if let job = model.translationJobs.first(where: { $0.id == id }) {
                switch job.state { case .finished, .failed, .cancelled: return job; default: break }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "FlayerTranslationTestTimeout", code: 1)
    }
    private let ass = "[Events]\nDialogue: 0,0:00:00.00,0:00:02.00,Main,,0,0,0,,{\\pos(160,90)}Hello\n"
}

@Suite("Encrypted translation cache and glossary")
struct TranslationCacheTests {
    @Test func ciphertextPersistsWithoutPlaintextAndNamespacesLanguagePairs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = Data(repeating: 42, count: 32)
        let cache = try TranslationCacheStore(directory: folder, encryptionKey: key)
        let digest = TranslationCacheStore.digest(engine: "apple", sourceLanguage: "en", targetLanguage: "zh", text: "secret source", glossary: [])
        try await cache.put("机密译文", for: digest)
        let data = try Data(contentsOf: folder.appendingPathComponent(digest + ".cache"))
        #expect(!String(decoding: data, as: UTF8.self).contains("机密译文"))
        #expect(!String(decoding: data, as: UTF8.self).contains("secret source"))
        let reopened = try TranslationCacheStore(directory: folder, encryptionKey: key)
        #expect(await reopened.value(for: digest) == "机密译文")
        let other = TranslationCacheStore.digest(engine: "apple", sourceLanguage: "en", targetLanguage: "ja", text: "secret source", glossary: [])
        #expect(other != digest)
        #expect(await reopened.value(for: other) == nil)
        try await reopened.clear()
        #expect(await reopened.value(for: digest) == nil)
    }
    @Test func glossaryIsExactAndNeverSendsPlaceholderMarkup() async throws {
        let provider = JobTestTranslator(response: "译文")
        let translator = try CachedGlossarySubtitleTranslator(underlying: provider, engineIdentity: "test",
            glossary: [.init(source: "cat", target: "猫")])
        let output = try await translator.translate("A cat in cathedral", sourceLanguage: "en", targetLanguage: "zh")
        #expect(output.contains("猫"))
        let requests = await provider.requests
        #expect(requests == ["A", "in cathedral"])
        #expect(requests.allSatisfy { !$0.contains("{") && !$0.contains("<") })
    }
}
