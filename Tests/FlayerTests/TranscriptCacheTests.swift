import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite struct TranscriptCacheTests {
    @Test func remoteKeysStripCredentialsAndIncludeContentVersion() throws {
        let first = try #require(URL(string: "https://fixture:example@video.invalid/movie.mp4?marker=one#part"))
        let second = try #require(URL(string: "https://video.invalid/movie.mp4?marker=two"))
        let identity = try #require(TranscriptIdentity.direct(first, size: 42))
        #expect(identity == TranscriptIdentity.direct(second, size: 42))
        #expect(identity != TranscriptIdentity.direct(second, size: 43))
        #expect(identity.digest.count == 64)
        #expect(identity.digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
        let version = RemoteDriveVersion(size: 42, etag: "version-one", modified: Date(timeIntervalSince1970: 0))
        #expect(TranscriptIdentity.drive(first, version: version) == TranscriptIdentity.drive(second, version: version))
        #expect(TranscriptIdentity.drive(first, version: version) != TranscriptIdentity.drive(first, version: .init(size: 43)))
        let page1 = try #require(URL(string: "https://www.bilibili.com/video/BV123?p=2&marker=one#end"))
        let page2 = try #require(URL(string: "https://m.bilibili.com/video/BV123?marker=two&p=2"))
        let page3 = try #require(URL(string: "https://www.bilibili.com/video/BV123?p=3"))
        #expect(TranscriptIdentity.web(page1) == TranscriptIdentity.web(page2))
        #expect(TranscriptIdentity.web(page1) != TranscriptIdentity.web(page3))
        let watch = try #require(URL(string: "https://www.youtube.com/watch?v=A123456789b&marker=fixture"))
        let short = try #require(URL(string: "https://youtu.be/A123456789b"))
        #expect(TranscriptIdentity.web(watch) != nil)
        #expect(TranscriptIdentity.web(watch) == TranscriptIdentity.web(short))
    }

    @Test func webPagesWithoutACanonicalRuleKeepTheirContentSelectingQuery() throws {
        func identity(_ text: String) throws -> TranscriptIdentity? { TranscriptIdentity.web(try #require(URL(string: text))) }
        let first = try #require(try identity("https://www.douyin.com/video?modal_id=111"))
        #expect(first != (try identity("https://www.douyin.com/video?modal_id=222")))
        #expect(try identity("https://video.invalid/watch.php?id=7") != (try identity("https://video.invalid/watch.php?id=8")))
        // Tracking parameters, the fragment and the order of the items do not change what the page shows.
        #expect(first == (try identity("https://www.douyin.com/video?utm_source=share&modal_id=111#top")))
        #expect(try identity("https://video.invalid/p?a=1&b=2") == (try identity("https://video.invalid/p?b=2&a=1")))
        #expect(try identity("https://video.invalid/p?a=1&b=2") != (try identity("https://video.invalid/p?a=1")))
        // A YouTube page without a video id (a playlist) names no single video: no identity at all.
        #expect(try identity("https://www.youtube.com/playlist?list=PL0123456789") == nil)
    }

    @Test func localKeyChangesWithFileSizeAndModificationTime() throws {
        let files = TranscriptionScratchFiles()
        try files.prepare()
        let url = files.folder.appendingPathComponent("movie.mp4")
        let oldDate = Date(timeIntervalSince1970: 100)
        let newDate = Date(timeIntervalSince1970: 200)
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        let initial = try #require(TranscriptIdentity.local(url))
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: url.path)
        #expect(TranscriptIdentity.local(url) != initial)
        try Data([1, 2]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        #expect(TranscriptIdentity.local(url) != initial)
    }

    @Test func legacyPanelUsesTemporaryOutputWithHistoryOff() throws {
        let files = TranscriptionScratchFiles()
        try files.prepare()
        let root = files.folder.appendingPathComponent("Cache")
        let cache = FlayerTranscriptCache(directory: root, writesLegacyCache: { false })
        let staged = try cache.write("staged", name: "transcript.srt", generation: cache.generation)
        #expect(FileManager.default.fileExists(atPath: staged.path))
        #expect(!FileManager.default.fileExists(atPath: root.path))
        cache.clear()
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test func manifestRoundTripsAndExactLookupKeepsVariants() async throws {
        let files = TranscriptionScratchFiles()
        try files.prepare()
        let root = files.folder.appendingPathComponent("Cache")
        let cache = FlayerTranscriptCache(directory: root)
        let raw = files.folder.appendingPathComponent("raw.srt")
        let translation = files.folder.appendingPathComponent("translated.srt")
        try Data("raw".utf8).write(to: raw)
        try Data("translated".utf8).write(to: translation)
        let identity = try #require(TranscriptIdentity.direct(URL(string: "https://video.invalid/movie.mp4?marker=fixture")!, size: 42))
        let options = TranscriptionPipelineOptions(translates: true, targetLanguage: "fr", spokenLanguage: "en")
        let translated = TranscriptVariant(engine: .whisper, model: URL(fileURLWithPath: "/models/ggml-fixture.bin"), options: options)
        let plain = TranscriptVariant(engine: .apple, options: .init(spokenLanguage: "en"))
        let written = try cache.publish(identity: identity, variant: translated, transcript: raw, translation: translation,
                                        lineCount: 2, detectedLanguage: "en", translatedLineCount: 2, generation: cache.generation,
                                        now: Date(timeIntervalSince1970: 0))
        let rawEntry = try cache.publish(identity: identity, variant: plain, transcript: raw, translation: nil,
                                         lineCount: 2, detectedLanguage: nil, translatedLineCount: nil, generation: cache.generation,
                                         now: Date(timeIntervalSince1970: 1))
        let reopened = FlayerTranscriptCache(directory: root)
        let found = try #require(await reopened.lookup(identity, variant: translated))
        #expect(found.manifest == written.manifest)
        #expect(found == written)
        #expect(try Data(contentsOf: found.subtitle) == Data("translated".utf8))
        #expect(await reopened.lookup(identity, variant: plain) == rawEntry)
        #expect(await reopened.lookup(identity) == found)
        #expect(found.subtitle.path.contains(identity.digest))
        #expect(!found.subtitle.path.contains("video.invalid") && !found.subtitle.path.contains("marker"))
        let oldGeneration = reopened.generation
        reopened.clear()
        #expect(await reopened.lookup(identity) == nil)
        #expect(throws: CancellationError.self) {
            try reopened.publish(identity: identity, variant: plain, transcript: raw, translation: nil,
                                 lineCount: 2, detectedLanguage: nil, translatedLineCount: nil, generation: oldGeneration)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func autoReuseRequiresHistoryPreferenceAndAnEntry() {
        for history in [false, true] {
            for preference in [false, true] {
                for entry in [false, true] {
                    #expect(FlayerTranscriptCache.shouldAutoReuse(history: history, preference: preference, hasEntry: entry)
                            == (history && preference && entry))
                }
            }
        }
    }

    @Test func whisperKeysSeparateQualityVADPromptAndTimingWithoutStoringPromptText() throws {
        let model = URL(fileURLWithPath: "/Fixture/ggml-small-q5_1.bin")
        let phrase = "Lovelace and Babbage"
        var options = TranscriptionPipelineOptions(spokenLanguage: "en")
        func variant(_ vad: Bool = false) -> TranscriptVariant {
            TranscriptVariant(engine: .whisper, model: model, options: options, vadEnabled: vad)
        }
        let balanced = variant()
        let vad = variant(true)
        options.quality = .fast
        let fast = variant()
        options.quality = .precise
        let precise = variant()
        options.quality = .balanced
        options.promptDigest = TranscriptionPrompt.digest(phrase)
        let prompted = variant()
        options.promptDigest = TranscriptionPrompt.digest("Analytical Engine")
        let otherPrompt = variant()
        let old = TranscriptVariant(engine: .whisper, model: model, options: options, timingVersion: 1)
        let keys = [balanced, vad, fast, precise, prompted, otherPrompt, old].map(\.key)
        #expect(Set(keys).count == keys.count)
        #expect(TranscriptionPrompt.digest("  \(phrase) \n") == prompted.promptDigest)
        #expect(TranscriptionPrompt.digest(" \t\n") == nil)
        let serialized = try JSONEncoder().encode(prompted)
        #expect(!String(decoding: serialized, as: UTF8.self).contains(phrase))
        #expect(try JSONDecoder().decode(TranscriptVariant.self, from: serialized) == prompted)
    }

    @Test func oldWhisperVariantsStillDecodeWithTheirOriginalKeys() throws {
        let legacy = try JSONDecoder().decode(TranscriptVariant.self, from: Data(
            #"{"engine":"whisper","modelDigest":"fixture","language":"ja","timingVersion":1}"#.utf8))
        #expect(legacy.quality == nil && legacy.vadEnabled == nil && legacy.promptDigest == nil)
        #expect(legacy.key == transcriptDigest(parts: ["whisper", "fixture", "ja", "", "", "", "1"]))
    }

    @Test func oldPreferencesDefaultToAutoReuseAndPersistAnExplicitOff() throws {
        var preferences = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"persistHistory":false}"#.utf8))
        #expect(preferences.autoReuseTranscripts)
        #expect(!preferences.persistHistory)
        preferences.autoReuseTranscripts = false
        let restored = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(!restored.autoReuseTranscripts)
    }

    @Test func liveSourceIsRefusedBeforeResolvingIt() throws {
        var stream = MediaSource(url: try #require(URL(string: "https://video.invalid/stream.m3u8")), kind: .url)
        stream.isLiveStream = true
        #expect(throws: AudioExtractionError.live) { try TranscriptionInput.kind(of: stream, webVideo: false) }
    }

    @Test func cancellingTranslationDiscardsStagedFilesAndSkipsPublication() async throws {
        let started = AsyncStream<Void>.makeStream()
        let wait = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish(); wait.continuation.finish() }
        let files = TranscriptionScratchFiles()
        try files.prepare()
        let raw = files.folder.appendingPathComponent("transcript.srt")
        let options = TranscriptionPipelineOptions(translates: true, spokenLanguage: "en")
        let pipeline = TranscriptionPipeline(options: options)
        var published = false
        let dependencies = TranscriptionPipelineDependencies(
            transcribe: { _ in .init(cues: [.init(start: 0, end: 1, text: "Hello")], detectedLanguage: nil, note: nil) },
            cancelTranscription: {},
            writeTranscript: { _ in try Data("staged".utf8).write(to: raw); return raw },
            loadTranscript: { _, _ in },
            translate: { _, _ in
                started.continuation.yield(())
                var next = wait.stream.makeAsyncIterator()
                _ = await next.next()
                try Task.checkCancellation()
                return .init(output: raw, translatedLines: 1, warnings: [])
            },
            publish: { _, _, _ in published = true },
            discardStaging: { files.discard() })
        let run = pipeline.start(options: options, dependencies: dependencies)
        var signal = started.stream.makeAsyncIterator()
        _ = await signal.next()
        #expect(FileManager.default.fileExists(atPath: raw.path))
        pipeline.cancel()
        await run.value
        #expect(pipeline.state.outcome == .cancelled(.translate))
        #expect(!published)
        #expect(!FileManager.default.fileExists(atPath: files.folder.path))
    }
}
