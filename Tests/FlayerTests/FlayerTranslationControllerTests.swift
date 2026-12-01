import Foundation
import os
import CryptoKit
import Testing
@testable import Flayer

private actor JobTestTranslator: SubtitleTextTranslating {
    private(set) var requests: [String] = []
    let response: String
    let pause: (@Sendable () async -> Void)?
    init(response: String = "你好", pause: (@Sendable () async -> Void)? = nil) { self.response = response; self.pause = pause }
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        requests.append(text)
        await pause?()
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
            configuration: .init(persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials(),
            loadOutput: { loaded = $0 }, mediaIdentity: { "movie-A" })
        controller.translatorFactory = { _, _, _ in JobTestTranslator() }
        let id = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual)
        let job = try await finished(id, controller: controller)
        guard case .finished(let output) = job.state else { Issue.record("Job did not finish"); return }
        #expect(output.lastPathComponent == "01 原字幕.zh-Hans.双语.ass")
        #expect(loaded == output)
        #expect(try Data(contentsOf: source) == data)
        let exported = try String(contentsOf: output, encoding: .utf8)
        #expect(exported.contains("{\\pos(160,90)}Hello"))
        #expect(exported.contains("\\N{\\rMain}{\\pos(160,90)}你好"))
        #expect(job.completedSegments == 1 && job.totalSegments == 1)
        let second = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual)
        let repeated = try await finished(second, controller: controller)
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
        let controller = FlayerTranslationController(model: model,
            configuration: .init(persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials())
        let translating = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        controller.translatorFactory = { _, _, _ in
            JobTestTranslator {
                translating.continuation.yield(())
                var signals = release.stream.makeAsyncIterator()
                _ = await signals.next()
            }
        }
        let id = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        var translationSignals = translating.stream.makeAsyncIterator()
        _ = await translationSignals.next()
        let enteredWait = AsyncStream<Void>.makeStream()
        var waiterFinished = false
        let waiter = Task { @MainActor in
            enteredWait.continuation.yield(())
            await controller.waitForTranslation(id)
            waiterFinished = true
        }
        var waitSignals = enteredWait.stream.makeAsyncIterator()
        _ = await waitSignals.next()
        #expect(!waiterFinished)
        release.continuation.yield(())
        await waiter.value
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
            configuration: .init(outputDirectory: folder, persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials(),
            exportTrack: { exportedTrack = $0; return source })
        controller.translatorFactory = { _, _, _ in JobTestTranslator() }
        let track = FlayerTrackID(kind: .subtitle, raw: "7")
        let id = try controller.startTranslation(track: track, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .translatedOnly)
        let job = try await finished(id, controller: controller)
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
            configuration: .init(persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials(),
            loadOutput: { _ in loadCount += 1 }, mediaIdentity: { current })
        controller.translatorFactory = { _, _, _ in JobTestTranslator() }
        let cancelled = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        controller.cancelTranslation(cancelled)
        _ = try await finished(cancelled, controller: controller)
        #expect(model.translationJobs.first?.state == .cancelled)
        let switched = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        current = "B"
        let job = try await finished(switched, controller: controller)
        #expect(loadCount == 0)
        #expect(job.warnings.contains { $0.contains("播放媒体已切换") })
    }

    @Test func newItemHidesOldJobsAndPrunesTheirTerminalEntries() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("06 source.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: source, atomically: true, encoding: .utf8)
        let item = PlaybackItemState()
        item.begin(generation: 1)
        let model = FlayerPlayerModel()
        var loaded: [URL] = [], recordedGenerations: [UInt64] = []
        let controller = FlayerTranslationController(model: model,
            configuration: .init(persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials(),
            loadOutput: { loaded.append($0) }, playbackItem: item)
        controller.recordOutput = { _, _, _, _, generation, _ in recordedGenerations.append(generation) }
        let terminalStates: [FlayerTranslationJob.State] = [
            .finished(outputURL: source), .failed(.init(category: .network, message: "fixture")), .cancelled
        ]
        for state in terminalStates {
            controller.registerJob(.init(sourceName: source.lastPathComponent, engine: .deepLX,
                                         targetLanguage: "de", mode: .translatedOnly, state: state))
        }
        let translating = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        controller.translatorFactory = { _, _, _ in
            JobTestTranslator {
                translating.continuation.yield(())
                var signals = release.stream.makeAsyncIterator()
                _ = await signals.next()
            }
        }
        let previous = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        var translationSignals = translating.stream.makeAsyncIterator()
        _ = await translationSignals.next()
        #expect(controller.currentItemJobs.map(\.state) == terminalStates + [.running])

        item.begin(generation: 2)
        #expect(controller.currentItemJobs.isEmpty)
        controller.discardObsoleteTerminalJobs()
        #expect(model.translationJobs.map(\.id) == [previous])

        controller.translatorFactory = { _, _, _ in JobTestTranslator() }
        let current = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        let currentJob = try await finished(current, controller: controller)
        guard case .finished(let currentOutput) = currentJob.state else { Issue.record("Current job failed"); return }
        #expect(controller.currentItemJobs == [currentJob])

        release.continuation.yield(())
        let previousJob = try await finished(previous, controller: controller)
        guard case .finished(let previousOutput) = previousJob.state else { Issue.record("Old job did not finish"); return }
        #expect(previousOutput != currentOutput)
        #expect(FileManager.default.fileExists(atPath: previousOutput.path))
        #expect(loaded == [currentOutput])
        #expect(recordedGenerations == [2, 1])
        #expect(controller.currentItemJobs == [currentJob])

        item.begin(generation: 3)
        controller.discardObsoleteTerminalJobs()
        #expect(model.translationJobs.isEmpty)
        #expect(controller.currentItemJobs.isEmpty)
    }

    @Test func aQueuedTrackJobCannotExportATrackFromTheNextItem() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = PlaybackItemState()
        item.begin(generation: 1)
        var exported: [FlayerTrackID] = []
        let controller = FlayerTranslationController(model: FlayerPlayerModel(),
            configuration: .init(outputDirectory: folder, persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials(),
            exportTrack: { track in exported.append(track); return folder.appendingPathComponent("07 source.srt") }, playbackItem: item)
        let id = try controller.startTranslation(track: .init(kind: .subtitle, raw: "1"), sourceLanguage: "en",
                                                 targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        item.begin(generation: 2)
        let job = try await finished(id, controller: controller)
        #expect(job.state == .cancelled)
        #expect(exported.isEmpty)
        #expect(controller.currentItemJobs.isEmpty)
    }

    @Test func authFailureAndInvalidAppleSourceMapToChineseContractErrors() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("04 source.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nSecret subtitle\n".write(to: source, atomically: true, encoding: .utf8)
        let model = FlayerPlayerModel()
        let controller = FlayerTranslationController(model: model,
            configuration: .init(persistentCacheEnabled: false, cacheDirectory: folder), credentials: JobMemoryCredentials())
        controller.translatorFactory = { _, _, _ in JobFailTranslator() }
        let id = try controller.startTranslation(source: source, sourceLanguage: "en", targetLanguage: "zh", engine: .deepLX, mode: .bilingual)
        let job = try await finished(id, controller: controller)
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
    private func finished(_ id: UUID, controller: FlayerTranslationController) async throws -> FlayerTranslationJob {
        await controller.waitForTranslation(id)
        let job = try #require(controller.model.translationJobs.first { $0.id == id })
        switch job.state {
        case .finished, .failed, .cancelled: return job
        case .preparing, .running: throw NSError(domain: "FlayerTranslationJobNotTerminal", code: 1)
        }
    }
    private let ass = "[Events]\nDialogue: 0,0:00:00.00,0:00:02.00,Main,,0,0,0,,{\\pos(160,90)}Hello\n"
}

@Suite("Encrypted translation cache and glossary", .serialized)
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
    @Test func clearingRenamesTheFolderAndLeavesTheUnlinkingToTheBackground() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = parent.appendingPathComponent("Translations", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let key = Data(repeating: 9, count: 32)
        let cache = try TranslationCacheStore(directory: folder, encryptionKey: key)
        let digest = TranslationCacheStore.digest(engine: "apple", sourceLanguage: "en", targetLanguage: "de", text: "one", glossary: [])
        try await cache.put("eins", for: digest)
        let unrelated = folder.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: unrelated)
        let fenced = try TranslationCacheStore(directory: folder, encryptionKey: key, jobGeneration: TranslationCacheStore.generation(directory: folder))
        let handed = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let original = TranslationCacheStore.tombstoneRemover
        let ownParent = parent.resolvingSymlinksInPath().path
        // Other suites that clear a cache meanwhile still reach the real remover.
        TranslationCacheStore.tombstoneRemover = { url in
            if url.deletingLastPathComponent().resolvingSymlinksInPath().path == ownParent { handed.withLock { $0.append(url) } }
            else { original(url) }
        }
        defer { TranslationCacheStore.tombstoneRemover = original }

        try TranslationCacheStore.clear(directory: folder)

        // The entry is gone from the cache folder at once, but nothing was unlinked on this thread: it sits in the tombstone.
        let tombstones = handed.withLock { $0 }
        let tombstone = try #require(tombstones.first)
        #expect(tombstones.count == 1)
        #expect(FileManager.default.fileExists(atPath: tombstone.appendingPathComponent(digest + ".cache").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(digest + ".cache").path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(await cache.value(for: digest) == nil)
        // A write that began before the clear is refused; a new one lands in the fresh folder.
        await #expect(throws: CancellationError.self) { try await fenced.put("stale", for: digest) }
        try await cache.put("neu", for: digest)
        #expect(await cache.value(for: digest) == "neu")
        TranslationCacheStore.removeTombstones(for: tombstone)
        #expect(!FileManager.default.fileExists(atPath: tombstone.path))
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
