import Foundation
import Testing
@testable import Flayer

/// The transcription panel's model list, language rules, source and stored result, the Settings list of discovered models and the AI
/// rows of the subtitle inspector with their delete flow. Fakes and temporary folders only: no recognition, no network, no real home.
@MainActor
@Suite("Transcription panel and subtitle rows: front end")
struct TranscriptionPanelFrontEndTests {

    // MARK: Doubles

    private final class MemoryDefaults: TranscriptionStateDefaults {
        var values: [String: Any] = [:]
        func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
        func string(forKey key: String) -> String? { values[key] as? String }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    private struct Tree {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-PanelModels-" + UUID().uuidString, isDirectory: true)
        var installed: URL { root.appendingPathComponent("managed", isDirectory: true) }
        var external: URL { root.appendingPathComponent("external", isDirectory: true) }

        init() throws {
            for url in [installed, external] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        }

        /// A sparse file with the GGML magic, large enough to count as a speech model.
        @discardableResult
        func model(in folder: URL, _ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data([0x6c, 0x6d, 0x67, 0x67, 0]).write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 2 << 20)
            return url
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @MainActor private final class FakeBackend: TranscriptionBackend {
        var input: Result<TranscriptionInput, Error> = .success(TranscriptionInput(kind: .webVideo, displayName: "Rainy Night Walk", playbackGeneration: 1))
        var entry: CachedTranscript?
        var attach: Result<Bool, Error> = .success(true)
        var facts = (name: "AI 识别字幕 · 日语 · Whisper small", inUse: false)
        private(set) var lookups: [TranscriptVariant] = []
        private(set) var used: [CachedTranscript] = []
        /// A test that wants the attach to wait: `onEnter` tells that it started, `hold` is what it waits for.
        var onEnter: (() -> Void)?
        var hold: AsyncStream<Void>?

        func transcriptionInput() throws -> TranscriptionInput { try input.get() }
        func cachedTranscript(for input: TranscriptionInput, variant: TranscriptVariant) async -> CachedTranscript? {
            lookups.append(variant)
            return entry
        }
        func useCachedTranscript(_ entry: CachedTranscript, for input: TranscriptionInput) async throws -> Bool {
            used.append(entry)
            onEnter?()
            if let hold { for await _ in hold { break } }
            return try attach.get()
        }
        func storedTranscriptFacts(_ entry: CachedTranscript) -> (name: String, inUse: Bool) { facts }
    }

    private static let created = Date(timeIntervalSince1970: 1_790_000_000)

    private static func stored(_ variant: TranscriptVariant) -> CachedTranscript {
        CachedTranscript(manifest: .init(identity: .init(digest: String(repeating: "a", count: 64)), variant: variant, revision: UUID(), createdAt: created,
                                         lineCount: 412, detectedLanguage: "ja", translatedLineCount: nil),
                         transcript: URL(fileURLWithPath: "/Fixture/transcript.srt"), translation: nil)
    }

    // MARK: T1 model list

    @Test func theModelListShowsEachDiscoveredModelWithItsSourceAndVerificationAndKeepsTheRememberedOne() async throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let own = try tree.model(in: tree.installed, "ggml-installed.bin")
        let found = try tree.model(in: tree.external, "ggml-discovered.bin")
        let discovery = WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: [])
        let defaults = MemoryDefaults()
        defaults.set(found.path, forKey: TranscriptionState.Remembered.model)
        let state = TranscriptionState(defaults: defaults, discovery: discovery)

        let refresh = state.refreshModels()
        #expect(state.isRefreshingModels, "the panel shows its searching line while the folders are read")
        await refresh.value
        #expect(!state.isRefreshingModels)

        let rows = state.availableModels
        #expect(rows.map(\.url) == [own, found])
        #expect(rows[0].sourceText == FL("Flayer 模型文件夹"))
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(rows[1].sourceText == FL("发现于 \(verbatim: WhisperAvailableModel.displayPath(tree.external, home: home))"))
        #expect(rows.map(\.verificationText) == [FL("未验证"), FL("未验证")])
        #expect(rows.allSatisfy { !$0.sizeText.isEmpty && !$0.displayName.isEmpty })
        #expect(state.model == found, "the remembered choice stays selected")
    }

    @Test func anEmptyInventoryOffersTheDownloadAndNoTextAsksForAFileToBeCopiedIntoAFolder() async throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let state = TranscriptionState(defaults: MemoryDefaults(),
                                       discovery: WhisperModelDiscovery(modelFolder: tree.installed, roots: [tree.external], catalogue: []))
        await state.refreshModels().value
        #expect(state.availableModels.isEmpty && state.model == nil)
        #expect(state.canDownloadModels, "the in-app download is enabled when there is nothing to use")
        #expect(state.whisperModelsProblem == nil)

        // No table asks for a file to be put into a folder any more, and the panel sources do not carry the old note.
        let localization = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization")
        for name in ["en", "de", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"] {
            let text = try String(contentsOf: localization.appendingPathComponent(name + ".json"), encoding: .utf8)
            #expect(!text.contains("放进模型文件夹"), "\(name) still carries a copy-the-file instruction")
        }
        let panels = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Flayer/Panels")
        for file in ["FlayerFeaturePanels.swift", "TranscriptionPanelParts.swift"] {
            let text = try String(contentsOf: panels.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("放进模型文件夹") && !text.contains("打开模型文件夹"), "\(file)")
        }
    }

    @Test func theSettingsListShowsDiscoveredModelsReadOnlyAndFlayersOwnCopyWithItsBadge() throws {
        let folder = URL(fileURLWithPath: "/Fixture/Models", isDirectory: true)
        let own = WhisperAvailableModel(url: folder.appendingPathComponent("ggml-small-q5_1.bin"), bytes: 190_085_487, source: .flayer,
                                        entry: WhisperModelCatalog.entry(forFileName: "ggml-small-q5_1.bin"), vadURL: nil)
        let elsewhere = URL(fileURLWithPath: "/Fixture/Elsewhere", isDirectory: true)
        let found = WhisperAvailableModel(url: elsewhere.appendingPathComponent("ggml-large.bin"), bytes: 1 << 30,
                                          source: .discovered(folder: elsewhere), entry: nil, vadURL: nil)
        let model = WhisperModelListModel(folder: folder, listFiles: { _ in [WhisperFolderFile(name: "ggml-small-q5_1.bin", bytes: 190_085_487)] })
        model.apply(WhisperModelInventory(modelFolder: folder, models: [own, found]))
        #expect(model.rows.map(\.fileName) == ["ggml-small-q5_1.bin"], "only Flayer's own files are rows with a Delete button")
        #expect(model.discovered.map(\.url) == [found.url], "files outside the folder are listed read only")
        #expect(model.available(model.rows[0])?.verification == .verified)
        #expect(model.discovered[0].verificationText == FL("未验证"))
    }

    @Test func overallProgressStaysDeterminateWhileTheExtractionHasNoPositionYet() {
        var state = TranscriptionPipelineState(translates: false, separatesAudioExtraction: true)
        state.begin()
        #expect(state.steps[.extractAudio] == .running(nil, detail: .init(phase: .preparing)))
        #expect(TranscriptionState.overall(state) == 0)
    }

    // MARK: T2 language

    @Test func appleSpeechOffersNoAutomaticLanguageAndBlocksStartWithTheBackEndsReason() {
        let all = [("auto", "自动检测"), ("zh", "中文"), ("ja", "日语")]
        #expect(TranscriptionState.languageChoices(all, supportsAutomatic: true, current: "auto").map(\.0) == ["auto", "zh", "ja"])
        let apple = TranscriptionState.languageChoices(all, supportsAutomatic: false, current: "")
        #expect(apple.map(\.0) == ["", "zh", "ja"], "no 自动检测; the first entry is the unselected state")
        #expect(apple.first?.1 == FL("未选择"))
        #expect(TranscriptionState.languageChoices(all, supportsAutomatic: false, current: "ja").map(\.0) == ["zh", "ja"])

        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(usesAppleSpeech: true))
        let reason = AITranscriberError.spokenLanguageRequired.errorDescription
        #expect(state.language.isEmpty && !state.supportsAutomaticLanguage)
        #expect(state.spokenLanguageProblem == reason && reason != nil)
        #expect(state.startBlockReason == reason)
        state.language = "ja"
        #expect(state.startBlockReason == nil)
    }

    @Test func equalExplicitLanguagesBlockStartBeforeTheRunAndAutomaticDetectionDoesNot() {
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(translates: true, targetLanguage: "ja", language: "ja"))
        let refusal = TranscriptionPipelineLanguage.sameLanguageFailure(source: "ja", target: "ja")
        #expect(refusal != nil)
        #expect(state.targetLanguageProblem == refusal && state.startBlockReason == refusal)
        state.targetLanguage = "en"
        #expect(state.targetLanguageProblem == nil && state.startBlockReason == nil)
        state.targetLanguage = "ja"; state.language = "auto"
        #expect(state.targetLanguageProblem == nil, "the spoken language is not known before the run")
        state.language = "zh"; state.targetLanguage = "zh-Hans"
        #expect(state.targetLanguageProblem?.contains(FL("中文按简体处理；繁体文字稿无法在这里转换为简体。")) == true)
        state.targetLanguage = "zh-Hant"
        #expect(state.targetLanguageProblem == nil, "the two scripts stay distinct")
        state.language = "ja"; state.targetLanguage = "ja"; state.translates = false
        #expect(state.targetLanguageProblem == nil, "without a translation there is nothing to refuse")
    }

    @Test func aRefusedTranslationAfterAutomaticDetectionBlocksTheRetryUntilTheTargetChanges() {
        var run = TranscriptionPipelineState(translates: true, separatesAudioExtraction: true)
        run.begin()
        run.transcribed(TranscriptionOutput(cues: [SubtitleCue(start: 0, end: 1, text: "x")], detectedLanguage: "ja", note: nil))
        run.transcriptSaved(URL(fileURLWithPath: "/Fixture/t.srt"))
        run.fail(.translate, reason: TranscriptionPipelineLanguage.sameLanguageFailure(source: "ja", target: "ja") ?? "")
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(translates: true, targetLanguage: "ja", run: run, language: "auto"))
        #expect(state.canRetryTranslation)
        #expect(state.retryLanguageProblem == TranscriptionPipelineLanguage.sameLanguageFailure(source: "ja", target: "ja"))
        #expect(state.startBlockReason == nil, "a new run with automatic detection may still start")
        state.targetLanguage = "en"
        #expect(state.retryLanguageProblem == nil, "another target makes the retry possible")
    }

    // MARK: T3 source, stored result, cancel

    @Test func theSourceIsNamedWithItsKindAndALiveStreamIsRefusedWithTheBackEndsReason() {
        let backend = FakeBackend()
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot())
        for kind in [TranscriptionInput.Kind.localFile, .driveFile, .directURL, .webVideo, .mediaServer] {
            backend.input = .success(TranscriptionInput(kind: kind, displayName: "Episode 04", playbackGeneration: 3))
            state.refreshSource(backend)
            #expect(state.source == .ready(name: "Episode 04", kind: kind))
            #expect(!TranscriptionSourceStatus.kindText(kind).isEmpty)
            #expect(TranscriptionSourceStatus.isRemote(kind) == (kind != .localFile))
        }
        #expect(Set([TranscriptionInput.Kind.localFile, .driveFile, .directURL, .webVideo, .mediaServer].map(TranscriptionSourceStatus.kindText)).count == 5)
        backend.input = .failure(AudioExtractionError.live)
        state.refreshSource(backend)
        #expect(state.source == .refused(AudioExtractionError.live.errorDescription ?? ""))
        #expect(state.source.refusal == FL("直播不支持语音转写。") && !state.source.isReady)
        backend.input = .failure(TranscriptionInputError.noMedia)
        state.refreshSource(backend)
        #expect(state.source == .none(TranscriptionInputError.noMedia.errorDescription ?? ""))
    }

    @Test func aStoredResultIsOfferedAndBothActionsCallTheRightFunction() async throws {
        let model = URL(fileURLWithPath: "/Fixture/Models/ggml-small-q5_1.bin")
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, language: "ja"))
        let backend = FakeBackend()
        let expected = TranscriptVariant(engine: .whisper, model: model, options: TranscriptionPipelineOptions(
            translates: false, targetLanguage: "zh-Hans", mode: .bilingual, engine: .apple, speechEngine: .whisper, spokenLanguage: "ja"))
        backend.entry = Self.stored(expected)

        await state.refreshStored(backend, translation: .apple)
        #expect(backend.lookups.map(\.key) == [expected.key], "the lookup is keyed by the choices on the panel")
        let info = try #require(state.stored)
        #expect(info.name == backend.facts.name && info.date == Self.created && info.lineCount == 412 && !info.inUse)

        await state.useStored(backend)
        #expect(backend.used == [backend.entry].compactMap { $0 }, "使用已有结果 attaches the stored entry")
        #expect(state.stored?.inUse == true && state.message == nil)

        var started = 0
        state.redo { started += 1 }
        #expect(started == 1, "重新识别 starts a new run")
        #expect(state.stored != nil, "nothing was started in this test, so the offer is kept")
    }

    @Test func aResultThatIsHeldForMpvOrFailsToAttachSaysSoAndOneThatIsInUseIsShownAsSuch() async throws {
        let model = URL(fileURLWithPath: "/Fixture/Models/ggml-small-q5_1.bin")
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, language: "ja"))
        let backend = FakeBackend()
        let variant = try #require(state.storedVariant(translation: .apple))
        backend.entry = Self.stored(variant)
        backend.facts.inUse = true
        await state.refreshStored(backend, translation: .apple)
        #expect(state.stored?.inUse == true, "automatic reuse attached it already")

        backend.facts.inUse = false
        await state.refreshStored(backend, translation: .apple)
        backend.attach = .success(false)
        await state.useStored(backend)
        #expect(state.message == FL("已有识别好的字幕，切换到 mpv 内核后显示。") && state.stored?.inUse == false)
        backend.attach = .failure(AudioExtractionError.network)
        await state.useStored(backend)
        #expect(state.message == AudioExtractionError.network.errorDescription)

        backend.entry = nil
        await state.refreshStored(backend, translation: .apple)
        #expect(state.stored == nil, "no entry, no offer")
        let apple = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(usesAppleSpeech: true))
        let before = backend.lookups.count
        await apple.refreshStored(backend, translation: .apple)
        #expect(backend.lookups.count == before && apple.stored == nil, "Apple speech without a language has no variant to look for")
    }

    @Test func aRefusedOrMissingSourceBlocksStartAndOnlyAReadySourceLetsItThrough() {
        let model = URL(fileURLWithPath: "/Fixture/Models/ggml-small-q5_1.bin")
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, language: "ja"))
        let backend = FakeBackend()
        backend.input = .failure(AudioExtractionError.live)
        state.refreshSource(backend)
        #expect(state.startBlock == AudioExtractionError.live.errorDescription, "a live stream: the back end's refusal is the reason")
        backend.input = .failure(TranscriptionInputError.noMedia)
        state.refreshSource(backend)
        #expect(state.startBlock == TranscriptionInputError.noMedia.errorDescription)
        backend.input = .success(TranscriptionInput(kind: .driveFile, displayName: "Episode 04", playbackGeneration: 2))
        state.refreshSource(backend)
        #expect(state.startBlock == nil, "a source that can be recognised does not block")
        let apple = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(usesAppleSpeech: true))
        apple.refreshSource(backend)
        #expect(apple.startBlock == apple.spokenLanguageProblem && apple.startBlock != nil, "a ready source does not hide the language rule")
    }

    @Test func aStoredResultTakesTheStartButtonAwayAndAPressWhileItIsBeingAttachedIsIgnored() async throws {
        let model = URL(fileURLWithPath: "/Fixture/Models/ggml-small-q5_1.bin")
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [model], model: model, language: "ja"))
        let backend = FakeBackend()
        #expect(state.showsStartButton, "nothing stored: 开始 is the primary action")
        backend.entry = Self.stored(try #require(state.storedVariant(translation: .apple)))
        await state.refreshStored(backend, translation: .apple)
        #expect(!state.showsStartButton, "a stored result: 使用已有结果 is the only primary action, 重新识别 covers a new run")

        let entered = AsyncStream<Void>.makeStream(), gate = AsyncStream<Void>.makeStream()
        backend.onEnter = { entered.continuation.yield() }
        backend.hold = gate.stream
        let first = Task { @MainActor in await state.useStored(backend) }
        for await _ in entered.stream { break }
        #expect(state.isAttachingStored)
        await state.useStored(backend)
        #expect(backend.used.count == 1, "a second press while the first attach is going loads nothing again")
        gate.continuation.yield(); gate.continuation.finish()
        await first.value
        #expect(!state.isAttachingStored && backend.used.count == 1 && state.stored?.inUse == true)
    }

    @Test func cancelStopsTheJobAndReturnsThePanelToIdle() async throws {
        let started = AsyncStream<Void>.makeStream()
        let suspended = AsyncStream<Void>.makeStream()
        defer { suspended.continuation.finish() }
        let stopped = PanelTestBox<[String]>([])
        let dependencies = TranscriptionPipelineDependencies(
            transcribe: { _ in
                started.continuation.yield()
                var iterator = suspended.stream.makeAsyncIterator()
                _ = await iterator.next()
                try Task.checkCancellation()
                return TranscriptionOutput(cues: [], detectedLanguage: nil, note: nil)
            },
            cancelTranscription: { stopped.mutate { $0.append("transcriber") } },
            writeTranscript: { _ in throw CancellationError() },
            loadTranscript: { _, _ in },
            translate: { _, _ in throw CancellationError() })
        let options = TranscriptionPipelineOptions()
        let pipeline = TranscriptionPipeline(options: options)
        let state = TranscriptionState(snapshot: FlayerTranscriptionSnapshot(models: [URL(fileURLWithPath: "/Fixture/m.bin")], model: URL(fileURLWithPath: "/Fixture/m.bin")))
        state.adopt(pipeline)
        let task = pipeline.start(options: options, dependencies: dependencies)
        for await _ in started.stream { break }
        #expect(state.isRunning)

        state.cancel()
        #expect(state.isCancelling, "the button says so until the job has stopped")
        await task.value
        #expect(pipeline.state.outcome == .cancelled(.extractAudio), "the step that was running when the cancel came")
        #expect(stopped.value == ["transcriber"], "the real cancellation reached the speech engine")
        #expect(state.run == nil && state.message == nil && !state.isCancelling && !state.isRunning, "idle again, nothing left from the run")
    }

    // MARK: T4 subtitle rows and deletion

    private static func result(_ kind: AIResultRecord.Kind, file: String, fromCache: Bool = false, canDelete: Bool = true) -> AISubtitleTrackResult {
        let when = Date(timeIntervalSince1970: 1_790_000_000)
        let spoken = AIResultRecord.transcript(language: "ja", engine: .whisper, modelName: "small-q5_1", identity: nil, now: when)
        let record = kind == .transcript ? spoken : AIResultRecord.translation(language: "zh-Hans", engine: .apple, transcript: spoken, now: when)
        return AISubtitleTrackResult(record: record, fileName: file, fromCache: fromCache, canDelete: canDelete)
    }

    @Test func anAIRowShowsTheReadableNameAndOffersRemovalOnlyWhenTheResultCanBeDeleted() {
        let file = "ai.zh_SG.srt"
        let track = FlayerTrack(id: .init(kind: .subtitle, raw: "3"), title: file, language: "zh_SG", codec: "subrip", isExternal: true)
        let translation = Self.result(.translation, file: file, fromCache: true)
        let row = SubtitleRowPresentation(track: track, result: translation)
        #expect(row.title == translation.headline && row.subtitle == translation.engineText, "kind and language are the title, the engine is under it")
        #expect(translation.headline.components(separatedBy: " · ").count == 2 && row.subtitle != nil, "the language is in the title, which is never cut")
        #expect([row.title, row.subtitle].compactMap { $0 }.joined(separator: " · ") == translation.displayName)
        #expect(!row.title.contains(file) && !row.title.contains("SUBRIP"))
        #expect(row.help == file, "the file name is the tooltip")
        #expect(row.isFromCache && row.isRemovable)
        #expect(row.symbol == "character.bubble")

        let held = SubtitleRowPresentation(track: track, result: Self.result(.transcript, file: "ai.ja.srt", canDelete: false))
        #expect(!held.isRemovable && !held.isFromCache && held.symbol == "waveform.badge.mic")

        let embedded = FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "English", language: "en", codec: "subrip")
        let plain = SubtitleRowPresentation(track: embedded, result: nil)
        #expect(plain.title == trackTitle(embedded) && plain.subtitle == nil && plain.help == nil && !plain.isRemovable && !plain.isFromCache)
        #expect(plain.symbol == "captions.bubble")
        let loaded = FlayerTrack(id: .init(kind: .subtitle, raw: "4"), title: "movie.en.srt", language: "en", codec: "subrip", isExternal: true)
        let user = SubtitleRowPresentation(track: loaded, result: nil)
        #expect(user.title == trackTitle(loaded) && !user.isRemovable && user.symbol == "doc.text", "an ordinary subtitle is unchanged")
    }

    @Test func theConfirmationMapsToIncludingTranslationsCancelDeletesNothingAndAFailureShowsTheError() async {
        func flow(offers: Bool, answer: Bool?, fails: Error? = nil, log: PanelTestBox<[String]>) -> AISubtitleDeletionFlow {
            AISubtitleDeletionFlow(
                offersTranslations: { log.mutate { $0.append("offers") }; return offers },
                confirm: { asked in log.mutate { $0.append("asked:\(asked)") }; return answer },
                delete: { withTranslations in
                    log.mutate { $0.append("delete:\(withTranslations)") }
                    if let fails { throw fails }
                })
        }
        let both = PanelTestBox<[String]>([])
        #expect(await flow(offers: true, answer: true, log: both).run() == .deleted(includingTranslations: true))
        #expect(both.value == ["offers", "asked:true", "delete:true"])
        let only = PanelTestBox<[String]>([])
        #expect(await flow(offers: true, answer: false, log: only).run() == .deleted(includingTranslations: false))
        #expect(only.value == ["offers", "asked:true", "delete:false"])
        let none = PanelTestBox<[String]>([])
        #expect(await flow(offers: false, answer: false, log: none).run() == .deleted(includingTranslations: false))
        #expect(none.value == ["offers", "asked:false", "delete:false"], "no checkbox is offered without translations")
        let cancelled = PanelTestBox<[String]>([])
        #expect(await flow(offers: true, answer: nil, log: cancelled).run() == .cancelled)
        #expect(cancelled.value == ["offers", "asked:true"], "cancel deletes nothing")
        let failed = PanelTestBox<[String]>([])
        let outcome = await flow(offers: false, answer: false, fails: AISubtitleDeletionError.couldNotDelete, log: failed).run()
        #expect(outcome == .failed(AISubtitleDeletionError.couldNotDelete.errorDescription ?? ""))
        // The track list changed while the dialog was open: the person said yes to another subtitle, so nothing is deleted.
        let changed = PanelTestBox<[String]>([])
        let stale = AISubtitleDeletionFlow(
            offersTranslations: { changed.mutate { $0.append("offers") }; return true },
            confirm: { _ in changed.mutate { $0.append("asked") }; return true },
            delete: { _ in changed.mutate { $0.append("delete") } },
            stillCurrent: { false })
        #expect(await stale.run() == .cancelled)
        #expect(changed.value == ["offers", "asked"], "a changed track deletes nothing")
        #expect(FlayerDeleteAISubtitleDialog.answer(offers: false, checked: true) == false, "a checkbox that was not offered never counts")
        #expect(FlayerDeleteAISubtitleDialog.answer(offers: true, checked: true) && !FlayerDeleteAISubtitleDialog.answer(offers: true, checked: false))
    }

    // MARK: Strings and surfaces

    private static let newKeys = [
        "没有在这台 Mac 上找到 Whisper 模型。", "Apple 语音识别使用系统自带的识别功能，不需要下载模型。", "选择文件…", "未选择", "网络硬盘", "网络地址", "网页视频",
        "媒体服务器", "获取音频", "已有识别结果", "识别于 %@", "使用已有结果", "重新识别", "这个视频已经识别过，结果正在使用。", "这个视频已经识别过，可以直接使用。",
        "正在取消…", "在这台 Mac 上发现的模型", "这些模型不在 Flayer 的文件夹里，只能使用，不能在这里删除。", "删除这条字幕", "来自缓存",
        "字幕文件及其保存的副本会被删除，无法恢复。", "同时删除由它翻译出的字幕", "删除|subtitle", "正在查找 Whisper 模型…",
    ]

    @Test func everyNewStringHasARealTranslationInAllNineTables() throws {
        let folder = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization")
        for name in ["en", "de", "es", "fr", "ja", "ko", "pt-BR", "ru", "zh-Hant"] {
            let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name + ".json"))) as? [String: Any])
            let table = try #require(file["strings"] as? [String: String])
            for key in Self.newKeys {
                let value = try #require(table[key], "\(name) lacks \(key)")
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(name): empty \(key)")
                #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(name): placeholders of \(key)")
                if !["ja", "ko", "zh-Hant"].contains(name) { #expect(!FlayerLocalizationTests.hasCJK(value), "\(name): Chinese left in \(key)") }
                if name != "zh-Hant" { #expect(value != key, "\(name): \(key) is not translated") }
            }
        }
    }

    @Test func everyNewSurfaceIsRegisteredOnceAndNamesAreUnique() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        let expected = ["panel-transcription-models", "panel-transcription-models-narrow", "panel-transcription-searching", "panel-transcription-no-model",
                        "panel-transcription-apple-no-language", "panel-transcription-same-language", "panel-transcription-drive-running",
                        "panel-transcription-drive-cancelling", "panel-transcription-web-stored", "panel-transcription-web-stored-in-use",
                        "panel-transcription-live-refused", "panel-transcription-finished-warning", "inspector-subtitles-ai", "inspector-subtitles-ai-secondary",
                        "inspector-subtitles-ai-delete-failed", "dialog-delete-ai-subtitle", "dialog-delete-ai-subtitle-translations",
                        "settings-whisper-models-discovered"]
        for name in expected { #expect(names.contains(name), "missing surface \(name)") }
        #expect(Set(names).count == names.count)
    }
}

/// A box the doubles of a test write into from a `@Sendable` closure.
final class PanelTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ change: (inout Value) -> Void) { lock.lock(); defer { lock.unlock() }; change(&stored) }
}
