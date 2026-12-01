import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite struct AISubtitleResultTests {
    @Test func stagedAndPublishedRecordsKeepLanguagesEnginesCreationAndCacheOrigin() async throws {
        let fixture = try Fixture()
        let entry = try fixture.publish()
        let transcript = try #require(fixture.cache.result(at: fixture.raw, stagingFolders: [fixture.stage]))
        let translation = try #require(fixture.cache.result(at: fixture.translation, stagingFolders: [fixture.stage]))
        let cachedTranslationURL = try #require(entry.translation)
        let cachedTranscript = try #require(fixture.cache.result(at: entry.transcript))
        let cachedTranslation = try #require(fixture.cache.result(at: cachedTranslationURL))

        #expect(transcript.record.kind == .transcript)
        #expect(transcript.record.language == "ja")
        #expect(transcript.record.speechEngine == .whisper)
        #expect(transcript.record.modelName == "large-v3-turbo")
        #expect(transcript.record.createdAt == fixture.created)
        #expect(transcript.fileName == "01 recognition.srt")
        #expect(translation.record.kind == .translation)
        #expect(translation.record.language == "zh-Hans")
        #expect(translation.record.translationEngine == .deepLX)
        #expect(translation.record.createdAt == fixture.created)
        #expect(translation.record.transcriptID == transcript.record.id)
        #expect(!transcript.fromCache && !translation.fromCache)
        #expect(cachedTranscript.fromCache && cachedTranslation.fromCache)
        #expect(cachedTranscript.record.id == transcript.record.id)
        #expect(cachedTranslation.record.id == translation.record.id)
        #expect(cachedTranslation.fileName == "translation.srt")
        #expect(cachedTranslation.canDelete)

        FlayerL10n.$override.withValue(.en) {
            #expect(transcript.displayName == "AI Transcript · Japanese · Whisper large-v3-turbo")
            let language = Locale(identifier: "en").localizedString(forIdentifier: "zh-Hans")
            #expect(translation.displayName == ["AI Translation", language, "DeepLX"].compactMap { $0 }.joined(separator: " · "))
        }
        FlayerL10n.$override.withValue(.zhHans) {
            let locale = Locale(identifier: "zh-Hans")
            #expect(transcript.displayName == ["AI 识别字幕", locale.localizedString(forIdentifier: "ja"), "Whisper large-v3-turbo"].compactMap { $0 }.joined(separator: " · "))
            #expect(translation.displayName == ["AI 译文", locale.localizedString(forIdentifier: "zh-Hans"), "DeepLX"].compactMap { $0 }.joined(separator: " · "))
        }
    }

    @Test func legacyIndexedResultsUseManifestLanguageWithoutInventingEngineOrDate() throws {
        let fixture = try Fixture()
        let entry = try fixture.publish()
        try FileManager.default.removeItem(at: AIResultSidecar.url(for: entry.transcript))
        let translationURL = try #require(entry.translation)
        try FileManager.default.removeItem(at: AIResultSidecar.url(for: translationURL))
        let raw = try #require(fixture.cache.result(at: entry.transcript))
        let translated = try #require(fixture.cache.result(at: translationURL))
        #expect(raw.record.kind == .transcript && raw.record.language == "ja")
        #expect(translated.record.kind == .translation && translated.record.language == "zh-Hans")
        #expect(raw.record.speechEngine == nil && raw.record.modelName == nil && raw.record.createdAt == nil)
        #expect(translated.record.translationEngine == nil && translated.record.createdAt == nil)
    }

    @Test func deletionUnloadsTranslationAndInvalidatesExactReuse() async throws {
        let fixture = try Fixture()
        let entry = try fixture.publish()
        let translatedURL = try #require(entry.translation)
        let expected = Set([translatedURL.resolvingSymlinksInPath(), fixture.translation.resolvingSymlinksInPath()])
        var unloaded = Set<URL>()
        try await fixture.cache.deleteResult(at: fixture.translation, stagingFolders: [fixture.stage]) { urls in
            #expect(urls == expected)
            #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            #expect(fixture.cache.isDeleting(translatedURL))
            unloaded = urls
        }
        #expect(unloaded == expected)
        for url in unloaded {
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(!FileManager.default.fileExists(atPath: AIResultSidecar.url(for: url).path))
        }
        let reopened = fixture.reopen()
        #expect(await reopened.lookup(fixture.identity, variant: fixture.variant) == nil)
        #expect(await reopened.lookup(fixture.identity)?.subtitle == entry.transcript)
        #expect(FileManager.default.fileExists(atPath: fixture.raw.path))
    }

    @Test(arguments: [false, true])
    func deletingTranscriptKeepsOrCascadesItsTranslation(includeTranslation: Bool) async throws {
        let fixture = try Fixture()
        let entry = try fixture.publish()
        let translatedURL = try #require(entry.translation)
        try await fixture.cache.deleteResult(at: fixture.raw, includingTranslations: includeTranslation, stagingFolders: [fixture.stage]) { urls in
            #expect(urls.contains(entry.transcript.resolvingSymlinksInPath()))
            #expect(urls.contains(translatedURL.resolvingSymlinksInPath()) == includeTranslation)
        }
        let reopened = fixture.reopen()
        #expect(!FileManager.default.fileExists(atPath: entry.transcript.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.raw.path))
        #expect(FileManager.default.fileExists(atPath: translatedURL.path) == !includeTranslation)
        #expect(FileManager.default.fileExists(atPath: fixture.translation.path) == !includeTranslation)
        #expect(await reopened.lookup(fixture.identity)?.subtitle == (includeTranslation ? nil : translatedURL))
        #expect(await reopened.lookup(fixture.identity, variant: fixture.variant)?.subtitle == (includeTranslation ? nil : translatedURL))
    }

    @Test func outsideAndSymlinkedSubtitlesAreRefusedBeforeUnloading() async throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false)
        let link = fixture.root.appendingPathComponent("escape.srt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.raw)
        let linkDirectory = fixture.root.appendingPathComponent("Escape", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkDirectory, withDestinationURL: fixture.stage)
        let symlinkedRoot = fixture.files.folder.appendingPathComponent("Linked cache", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkedRoot, withDestinationURL: fixture.stage)
        for (cache, url) in [(fixture.cache, fixture.raw), (fixture.cache, link),
                             (fixture.cache, linkDirectory.appendingPathComponent(fixture.raw.lastPathComponent)),
                             (FlayerTranscriptCache(directory: symlinkedRoot), symlinkedRoot.appendingPathComponent(fixture.raw.lastPathComponent))] {
            await #expect(throws: AISubtitleDeletionError.outsideManagedFolders) {
                try await cache.deleteResult(at: url) { _ in Issue.record("An unmanaged file reached the player") }
            }
        }
        #expect(FileManager.default.fileExists(atPath: fixture.raw.path))
        #expect(FileManager.default.fileExists(atPath: AIResultSidecar.url(for: fixture.raw).path))
    }

    @Test func secondaryTrackDoesNotBecomePrimaryAndRemovalRestoresValidPredecessor() {
        func subtitle(_ id: Int) -> MPVTrack {
            .init(id: id, kind: "sub", title: "", language: "", codec: "", selected: true, external: false,
                  isDefault: false, forced: false, ffIndex: nil, externalFilename: nil, width: nil, height: nil, channels: nil)
        }
        #expect(AISubtitleSelection.isPrimary(subtitle(9), secondary: 12))
        #expect(!AISubtitleSelection.isPrimary(subtitle(12), secondary: 12))
        let transcript = URL(fileURLWithPath: "/fixture/recognition.srt")
        let translation = URL(fileURLWithPath: "/fixture/translation.srt")
        let urls = [3: transcript, 4: translation]
        let predecessors = [transcript: 1, translation: 3]
        let options: Set<Int> = [1, 3, 4, 5]
        #expect(AISubtitleSelection.fallback(from: 4, removing: [4], secondary: 5, available: options, urls: urls, previous: predecessors) == 3)
        #expect(AISubtitleSelection.fallback(from: 4, removing: [3, 4], secondary: 5, available: options, urls: urls, previous: predecessors) == 1)
        #expect(AISubtitleSelection.fallback(from: 4, removing: [3, 4], secondary: 1, available: options, urls: urls, previous: predecessors) == nil)
        #expect(AISubtitleSelection.fallback(from: 4, removing: [3, 4], secondary: 5, available: [3, 4, 5], urls: urls, previous: predecessors) == nil)
    }

    @MainActor
    private struct Fixture {
        let files = TranscriptionScratchFiles()
        let root: URL
        let stage: URL
        let cache: FlayerTranscriptCache
        let raw: URL
        let translation: URL
        let identity: TranscriptIdentity
        let created = Date(timeIntervalSince1970: 42)
        let variant = TranscriptVariant(engine: .whisper, options: .init(translates: true, targetLanguage: "zh-Hans", engine: .deepLX, spokenLanguage: "ja"))

        init() throws {
            try files.prepare()
            root = files.folder.appendingPathComponent("Cache", isDirectory: true)
            stage = files.folder.appendingPathComponent("Stage", isDirectory: true)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
            cache = FlayerTranscriptCache(directory: root)
            raw = stage.appendingPathComponent("01 recognition.srt")
            translation = stage.appendingPathComponent("02 translation.srt")
            identity = try #require(TranscriptIdentity.direct(URL(string: "https://video.invalid/movie.mp4")!, size: 42))
            try Data("fixture transcript".utf8).write(to: raw)
            try Data("fixture translation".utf8).write(to: translation)
            try AIResultSidecar.write(.transcript(language: "ja", engine: .whisper, modelName: "large-v3-turbo", identity: identity, now: created), nextTo: raw)
            _ = try cache.recordTranslation(at: translation, source: raw, language: "zh-Hans", engine: .deepLX, stagingFolder: stage, now: created)
        }

        func publish() throws -> CachedTranscript {
            try cache.publish(identity: identity, variant: variant, transcript: raw, translation: translation, lineCount: 1,
                              detectedLanguage: "ja", translatedLineCount: 1, generation: cache.generation, now: created)
        }

        func reopen() -> FlayerTranscriptCache { .init(directory: root) }
    }
}
