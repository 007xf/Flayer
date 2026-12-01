import Foundation
import Testing
@testable import Flayer

private final class PipelineCheckpoint: Sendable {
    private let entered = AsyncStream<Void>.makeStream()

    func suspendUntilCancellation() async throws {
        entered.continuation.finish()
        let suspended = AsyncStream<Void>.makeStream()
        defer { suspended.continuation.finish() }
        var iterator = suspended.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    func waitForEntry() async {
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}

/// Records what the pipeline asked its doubles to do, and plays the doubles' parts. Tests run one at a time on the main actor.
private final class Doubles: @unchecked Sendable {
    var log: [String] = []
    var transcribeLanguageSeen = 0
    var cues = [SubtitleCue(start: 0, end: 2, text: "Hello"), SubtitleCue(start: 2, end: 4, text: "World")]
    var detected: String? = "en"
    var transcribeError: Error?
    var transcribeGate: PipelineCheckpoint?
    var progressValues: [Double] = []
    var writeError: Error?
    var loadError: Error?
    var loadGate: PipelineCheckpoint?
    var translateError: Error?
    var translateGate: PipelineCheckpoint?
    var translateRequests: [TranscriptionTranslationRequest] = []
    var warnings: [String] = []
    var written: URL?
    let folder: URL

    init() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Pipeline-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    var dependencies: TranscriptionPipelineDependencies {
        TranscriptionPipelineDependencies(
            transcribe: { [self] progress in
                log.append("transcribe")
                for value in progressValues { progress(value) }
                try await transcribeGate?.suspendUntilCancellation()
                if let transcribeError { throw transcribeError }
                return TranscriptionOutput(cues: cues, detectedLanguage: detected, note: nil)
            },
            cancelTranscription: { [self] in log.append("cancel-transcriber") },
            writeTranscript: { [self] cues in
                log.append("write")
                if let writeError { throw writeError }
                let url = folder.appendingPathComponent("Movie.ai.auto.srt")
                try "1\n00:00:00,000 --> 00:00:02,000\nHello\n".write(to: url, atomically: true, encoding: .utf8)
                written = url
                return url
            },
            loadTranscript: { [self] _, _ in
                log.append("load")
                try await loadGate?.suspendUntilCancellation()
                if let loadError { throw loadError }
            },
            translate: { [self] request, progress in
                log.append("translate")
                translateRequests.append(request)
                progress(0.5)
                try await translateGate?.suspendUntilCancellation()
                if let translateError { throw translateError }
                return TranscriptionTranslationOutput(output: folder.appendingPathComponent("Movie.ai.auto.zh-Hans.双语.srt"), translatedLines: cues.count, warnings: warnings)  // l10n-ignore
            })
    }
}

private struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }

private let offOptions = TranscriptionPipelineOptions(translates: false, spokenLanguage: "auto")
private let onOptions = TranscriptionPipelineOptions(translates: true, targetLanguage: "zh-Hans", mode: .bilingual, engine: .openAICompatible, spokenLanguage: "auto")

@Suite("AI transcription pipeline", .serialized)
@MainActor
struct TranscriptionPipelineTests {
    @Test func appleAutoPreflightDoesNotExtractOrInvokeSpeech() async {
        var options = onOptions
        options.speechEngine = .apple
        let doubles = Doubles()
        let pipeline = TranscriptionPipeline(options: options)
        await pipeline.start(options: options, dependencies: doubles.dependencies).value
        #expect(doubles.log.isEmpty)
        #expect(pipeline.state.steps[.extractAudio] == .waiting)
        #expect(pipeline.state.outcome == .failed(.transcribe, reason: AITranscriberError.spokenLanguageRequired.localizedDescription))
    }

    @Test func onlyAChineseSameLanguageRefusalExplainsTheScriptRule() {
        let note = FL("中文按简体处理；繁体文字稿无法在这里转换为简体。")
        #expect(TranscriptionPipelineLanguage.sameLanguageFailure(source: "zh", target: "zh-Hans")?.hasSuffix(note) == true)
        #expect(TranscriptionPipelineLanguage.sameLanguageFailure(source: "en", target: "en")?.contains(note) == false)
        #expect(TranscriptionPipelineLanguage.sameLanguageFailure(source: "zh", target: "zh-Hant") == nil)
    }

    @Test func sameLanguageKeepsTheTranscriptAndBlocksRetryUntilTargetChanges() async throws {
        var options = onOptions
        options.targetLanguage = "zh-SG"
        let doubles = Doubles()
        doubles.detected = "zh_CN"
        let pipeline = TranscriptionPipeline(options: options)
        await pipeline.start(options: options, dependencies: doubles.dependencies).value
        let file = try #require(doubles.written)
        #expect(doubles.log == ["transcribe", "write", "load"])
        #expect(pipeline.state.translatedFile == nil)
        #expect(pipeline.state.transcriptFile == file)
        let locale = Locale(identifier: FlayerL10n.current.rawValue)
        let name = locale.localizedString(forIdentifier: "zh-Hans") ?? "zh-Hans"
        let reason = FL("源语言（\(name)）与目标语言（\(name)）相同，请选择其他目标语言。") + " " + FL("中文按简体处理；繁体文字稿无法在这里转换为简体。")
        #expect(pipeline.state.outcome == .failed(.translate, reason: reason))
        let retry = try #require(pipeline.startTranslationOnly(options: options, dependencies: doubles.dependencies))
        await retry.value
        #expect(pipeline.state.outcome == .failed(.translate, reason: reason))
        #expect(pipeline.state.translatedFile == nil)
        #expect(doubles.translateRequests.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: doubles.folder.path) == [file.lastPathComponent])
        options.targetLanguage = "zh-Hant"
        let differentScript = try #require(pipeline.startTranslationOnly(options: options, dependencies: doubles.dependencies))
        await differentScript.value
        #expect(doubles.translateRequests.map(\.targetLanguage) == ["zh-Hant"])
        #expect(pipeline.state.outcome == .finished)
    }

    // MARK: Switch off: what the panel always did

    @Test func withTheSwitchOffTheSameCallsHappenAsBeforeAndNothingIsTranslated() async {
        let doubles = Doubles()
        let pipeline = TranscriptionPipeline(options: offOptions)
        await pipeline.start(options: offOptions, dependencies: doubles.dependencies).value
        // Before the pipeline existed the panel transcribed, wrote the file, loaded it, and said so: nothing else.
        #expect(doubles.log == ["transcribe", "write", "load"])
        #expect(pipeline.state.outcome == .finished)
        #expect(pipeline.message == FL("完成：\(2) 句，已保存到 \(doubles.written!.lastPathComponent)"))
        #expect(pipeline.state.visibleSteps == [.transcribe])
        #expect(pipeline.state.steps[.translate] == nil)
        #expect(!pipeline.isRunning)
    }

    @Test func withTheSwitchOffFailuresAndCancelKeepTheEarlierWords() async throws {
        var doubles = Doubles(); doubles.transcribeError = AITranscriberError.failed("boom")
        var pipeline = TranscriptionPipeline(options: offOptions)
        await pipeline.start(options: offOptions, dependencies: doubles.dependencies).value
        #expect(pipeline.message == FL("识别失败：\("boom")"))
        #expect(doubles.log == ["transcribe"])

        doubles = Doubles(); doubles.cues = []
        pipeline = TranscriptionPipeline(options: offOptions)
        await pipeline.start(options: offOptions, dependencies: doubles.dependencies).value
        #expect(pipeline.message == FL("没有识别出语音"))
        #expect(doubles.log == ["transcribe"])  // nothing is written for nothing

        let gate = PipelineCheckpoint()
        doubles = Doubles(); doubles.transcribeGate = gate
        pipeline = TranscriptionPipeline(options: offOptions)
        let task = pipeline.start(options: offOptions, dependencies: doubles.dependencies)
        await gate.waitForEntry()
        pipeline.cancel()
        await task.value
        #expect(pipeline.message == FL("已取消"))
        #expect(doubles.log == ["transcribe", "cancel-transcriber"])
    }

    // MARK: Switch on: the flow

    @Test func withTheSwitchOnTheTranscriptGoesToTheTranslationAndAllThreeStepsEndDone() async {
        let doubles = Doubles(); doubles.progressValues = [0.05, 0.1, 0.55, 1]; doubles.warnings = ["note"]
        let pipeline = TranscriptionPipeline(options: onOptions)
        await pipeline.start(options: onOptions, dependencies: doubles.dependencies).value
        #expect(doubles.log == ["transcribe", "write", "load", "translate"])
        let request = doubles.translateRequests.first
        #expect(request?.source == doubles.written)
        #expect(request?.sourceLanguage == "en")  // auto: the language whisper reported
        #expect(request?.targetLanguage == "zh-Hans" && request?.engine == .openAICompatible && request?.mode == .bilingual)
        #expect(pipeline.state.steps[.extractAudio] == .done(count: nil))
        #expect(pipeline.state.steps[.transcribe] == .done(count: 2))
        #expect(pipeline.state.steps[.translate] == .done(count: 2))
        #expect(pipeline.state.outcome == .finished)
        #expect(pipeline.state.translatedFile?.lastPathComponent == "Movie.ai.auto.zh-Hans.双语.srt")  // l10n-ignore
        #expect(pipeline.message?.hasPrefix(FL("完成：\(2) 句，已翻译并保存到 \("Movie.ai.auto.zh-Hans.双语.srt")")) == true)  // l10n-ignore
        #expect(pipeline.message?.hasSuffix("note") == true)
    }

    @Test func theProgressOfTheSpeechEngineIsSplitIntoAudioAndTranscription() {
        var state = TranscriptionPipelineState(translates: true, separatesAudioExtraction: true)
        state.begin()
        #expect(state.steps[.extractAudio] == .running(nil, detail: .init(phase: .preparing)))
        state.transcriptionProgress(0.05)
        #expect(state.steps[.extractAudio] == .running(0.5, detail: .init(phase: .preparing)))
        #expect(state.steps[.transcribe] == .waiting)
        state.transcriptionProgress(0.55)
        #expect(state.steps[.extractAudio] == .done(count: nil))
        guard case .running(let value?, detail: nil) = state.steps[.transcribe] else { Issue.record("not running"); return }
        #expect(abs(value - 0.5) < 0.0001)
        // An engine that does not report its audio (Apple Speech) has no such step.
        var apple = TranscriptionPipelineState(translates: true, separatesAudioExtraction: false)
        apple.begin(); apple.transcriptionProgress(0.4)
        #expect(apple.steps[.extractAudio] == nil)
        #expect(apple.steps[.transcribe] == .running(0.4))
        #expect(apple.visibleSteps == [.transcribe, .translate])
    }

    @Test func detailedAudioProgressFollowsPreparingAndDoesNotReopenACompletedStep() async {
        let pipeline = TranscriptionPipeline(options: offOptions)
        let connecting = TranscriptionProgressDetail(phase: .connecting)
        let analysing = TranscriptionProgressDetail(phase: .analysing, bytesReceived: 32, totalBytes: 256)
        let downloading = TranscriptionProgressDetail(phase: .downloading, bytesReceived: 64, totalBytes: 256,
                                                      bytesPerSecond: 32, estimatedSecondsRemaining: 6)
        let summary = WhisperRunSummary(vadRequested: true, vadRan: true, speechSegments: 2, coarseTimingCues: 1,
                                        removedCues: 3, dtwRequested: false, dtwRan: false)
        var seen: [TranscriptionStepStatus] = []
        pipeline.onChange = {
            if let status = pipeline.state.steps[.extractAudio], seen.last != status { seen.append(status) }
        }
        defer { pipeline.onChange = nil }
        let doubles = Doubles()
        var dependencies = doubles.dependencies
        dependencies.transcribe = { progress in
            progress.audio(nil, connecting)
            progress.audio(nil, analysing)
            progress.audio(0.25, downloading)
            progress(0.1)
            progress.audio(0.5, downloading)
            return .init(cues: [.init(start: 0, end: 2, text: "Hello")],
                         detectedLanguage: "en", note: nil, whisperSummary: summary)
        }
        await pipeline.start(options: offOptions, dependencies: dependencies).value
        #expect(seen == [.running(nil, detail: .init(phase: .preparing)), .running(nil, detail: connecting),
                         .running(nil, detail: analysing), .running(0.25, detail: downloading), .done(count: nil)])
        #expect(pipeline.state.whisperSummary == summary)
        #expect(pipeline.state.audioProgressDetail == nil)
    }

    // MARK: Failures name their step and say what was kept

    @Test func noAudioTrackFailsTheExtractionStepAndKeepsNothing() async {
        let doubles = Doubles(); doubles.transcribeError = AITranscriberError.noAudioTrack
        let pipeline = TranscriptionPipeline(options: onOptions)
        await pipeline.start(options: onOptions, dependencies: doubles.dependencies).value
        let reason = AITranscriberError.noAudioTrack.localizedDescription
        #expect(pipeline.state.outcome == .failed(.extractAudio, reason: reason))
        #expect(pipeline.state.steps[.extractAudio] == .failed)
        #expect(pipeline.state.steps[.translate] == .waiting)
        #expect(pipeline.message == FL("提取音频这一步失败：\(reason)"))
        #expect(doubles.log == ["transcribe"])
    }

    @Test func aFailedTranscriptionNamesTheStepAndWritesNothing() async {
        let doubles = Doubles(); doubles.transcribeError = AITranscriberError.failed("model broke")
        let pipeline = TranscriptionPipeline(options: onOptions)
        await pipeline.start(options: onOptions, dependencies: doubles.dependencies).value
        #expect(pipeline.state.outcome == .failed(.transcribe, reason: "model broke"))
        #expect(pipeline.message == FL("转写这一步失败：\("model broke")"))
        #expect(pipeline.state.steps[.transcribe] == .failed)
        #expect(doubles.log == ["transcribe"])
        #expect(!pipeline.canRetryTranslation)
    }

    @Test(arguments: [false, true])
    func aMissingOnDeviceModelShowsTheLocalizedReason(translates: Bool) async {
        let options = translates ? onOptions : offOptions
        let doubles = Doubles()
        doubles.transcribeError = AITranscriberError.onDeviceModelUnavailable
        let pipeline = TranscriptionPipeline(options: options)
        await pipeline.start(options: options, dependencies: doubles.dependencies).value
        let reason = FL("这台 Mac 没有所选语言的本机语音识别模型，Apple 语音识别无法使用。请改用 Whisper。")
        let message = translates ? FL("转写这一步失败：\(reason)") : FL("识别失败：\(reason)")
        #expect(pipeline.state.outcome == .failed(.transcribe, reason: reason))
        #expect(pipeline.message == message)
        #expect(doubles.log == ["transcribe"])
    }

    @Test func aFailedLoadKeepsTheWrittenFileAndSaysItWasNotLoaded() async {
        let doubles = Doubles(); doubles.loadError = Failure(text: "no player")
        let pipeline = TranscriptionPipeline(options: onOptions)
        await pipeline.start(options: onOptions, dependencies: doubles.dependencies).value
        #expect(pipeline.state.failedStep == .transcribe)
        #expect(pipeline.message == FL("转写这一步失败：\("no player")") + "\n" + FL("转写字幕已保存：\("Movie.ai.auto.srt")"))
        #expect(FileManager.default.fileExists(atPath: doubles.written!.path))
        #expect(!doubles.log.contains("translate"))
    }

    @Test func aFailedTranslationKeepsTheLoadedTranscriptAndRetryRunsOnlyTheTranslation() async {
        let doubles = Doubles()
        doubles.translateError = FlayerError(category: .translationAuth, message: OpenAICompatibleFailure.authentication.humanMessage)
        let pipeline = TranscriptionPipeline(options: onOptions)
        await pipeline.start(options: onOptions, dependencies: doubles.dependencies).value
        let reason = OpenAICompatibleFailure.authentication.humanMessage
        #expect(pipeline.state.outcome == .failed(.translate, reason: reason))
        #expect(pipeline.state.steps[.transcribe] == .done(count: 2))
        #expect(pipeline.state.steps[.translate] == .failed)
        #expect(pipeline.message == FL("翻译这一步失败：\(reason)") + "\n" + FL("转写字幕已保存并加载：\("Movie.ai.auto.srt")"))
        #expect(FileManager.default.fileExists(atPath: doubles.written!.path))
        #expect(pipeline.canRetryTranslation)

        doubles.translateError = nil
        doubles.log = []
        await pipeline.startTranslationOnly(options: onOptions, dependencies: doubles.dependencies)?.value
        #expect(doubles.log == ["translate"])  // not transcribed, written or loaded again
        #expect(doubles.translateRequests.last?.source == doubles.written)
        #expect(pipeline.state.outcome == .finished)
        #expect(pipeline.state.steps[.translate] == .done(count: 2))
        #expect(!pipeline.canRetryTranslation)
    }

    @Test func aRetryUsesTheOptionsOfNowAndStaysOutWithoutAKeptFile() async {
        let doubles = Doubles()
        doubles.translateError = Failure(text: "x")
        let pipeline = TranscriptionPipeline(options: onOptions)
        #expect(pipeline.startTranslationOnly(options: onOptions, dependencies: doubles.dependencies) == nil)  // nothing kept yet
        await pipeline.start(options: onOptions, dependencies: doubles.dependencies).value
        doubles.translateError = nil
        var changed = onOptions; changed.targetLanguage = "de"; changed.mode = .translatedOnly; changed.engine = .deepLX
        await pipeline.startTranslationOnly(options: changed, dependencies: doubles.dependencies)?.value
        #expect(doubles.translateRequests.last?.targetLanguage == "de")
        #expect(doubles.translateRequests.last?.mode == .translatedOnly)
        #expect(doubles.translateRequests.last?.engine == .deepLX)
    }

    // MARK: Cancel at each step keeps what was written

    @Test func cancelDuringTheTranscriptionWritesNothing() async throws {
        let gate = PipelineCheckpoint()
        let doubles = Doubles(); doubles.transcribeGate = gate; doubles.progressValues = [0.5]
        let pipeline = TranscriptionPipeline(options: onOptions)
        let progress = AsyncStream<Void>.makeStream()
        pipeline.onChange = { [weak pipeline] in
            if pipeline?.state.runningStep == .transcribe {
                progress.continuation.finish()
            }
        }
        let task = pipeline.start(options: onOptions, dependencies: doubles.dependencies)
        await gate.waitForEntry()
        var reports = progress.stream.makeAsyncIterator()
        _ = await reports.next()
        #expect(pipeline.state.steps[.transcribe] != .waiting)
        pipeline.cancel()
        await task.value
        #expect(pipeline.state.outcome == .cancelled(.transcribe))
        #expect(pipeline.state.steps[.transcribe] == .cancelled)
        #expect(pipeline.message == FL("已取消"))
        #expect(doubles.log == ["transcribe", "cancel-transcriber"])
        #expect(doubles.written == nil)
    }

    @Test func cancelDuringTheAudioExtractionIsCancelOfThatStep() async throws {
        let gate = PipelineCheckpoint()
        let doubles = Doubles(); doubles.transcribeGate = gate
        let pipeline = TranscriptionPipeline(options: onOptions)
        let task = pipeline.start(options: onOptions, dependencies: doubles.dependencies)
        await gate.waitForEntry()
        pipeline.cancel()
        await task.value
        #expect(pipeline.state.outcome == .cancelled(.extractAudio))
    }

    @Test func cancelWhileTheTranscriptIsBeingLoadedKeepsTheFile() async throws {
        let gate = PipelineCheckpoint()
        let doubles = Doubles(); doubles.loadGate = gate
        let pipeline = TranscriptionPipeline(options: onOptions)
        let task = pipeline.start(options: onOptions, dependencies: doubles.dependencies)
        await gate.waitForEntry()
        pipeline.cancel()
        await task.value
        #expect(pipeline.state.outcome == .cancelled(.transcribe))
        #expect(FileManager.default.fileExists(atPath: doubles.written!.path))
        #expect(pipeline.message == FL("已取消") + "\n" + FL("转写字幕已保存：\("Movie.ai.auto.srt")"))
        #expect(!doubles.log.contains("translate"))
    }

    @Test func cancelDuringTheTranslationKeepsTheLoadedTranscript() async throws {
        let gate = PipelineCheckpoint()
        let doubles = Doubles(); doubles.translateGate = gate
        let pipeline = TranscriptionPipeline(options: onOptions)
        let task = pipeline.start(options: onOptions, dependencies: doubles.dependencies)
        await gate.waitForEntry()
        pipeline.cancel()
        await task.value
        #expect(pipeline.state.outcome == .cancelled(.translate))
        #expect(pipeline.state.steps[.translate] == .cancelled)
        #expect(pipeline.state.steps[.transcribe] == .done(count: 2))
        #expect(pipeline.message == FL("已取消") + "\n" + FL("转写字幕已保存并加载：\("Movie.ai.auto.srt")"))
        #expect(FileManager.default.fileExists(atPath: doubles.written!.path))
        #expect(!pipeline.isRunning)
    }

    // MARK: Source language

    @Test func theSourceLanguageFollowsTheRuleOfTheSpec() {
        // Chosen by the person: used, whatever was detected.
        #expect(TranscriptionPipelineLanguage.source(spoken: "ja", detected: "en", engine: .apple) == "ja")
        #expect(TranscriptionPipelineLanguage.source(spoken: "zh", detected: nil, engine: .deepLX) == "zh-Hans")
        // Automatic: what whisper detected.
        #expect(TranscriptionPipelineLanguage.source(spoken: "auto", detected: "de", engine: .apple) == "de")
        #expect(TranscriptionPipelineLanguage.source(spoken: "auto", detected: "zh", engine: .openAICompatible) == "zh-Hans")
        // Nothing detected: the engines that detect by themselves say "auto"; Apple cannot.
        #expect(TranscriptionPipelineLanguage.source(spoken: "auto", detected: nil, engine: .deepLX) == "auto")
        #expect(TranscriptionPipelineLanguage.source(spoken: "auto", detected: nil, engine: .openAICompatible) == "auto")
        #expect(TranscriptionPipelineLanguage.source(spoken: "auto", detected: nil, engine: .apple) == nil)
        #expect(TranscriptionPipelineLanguage.translationCode("en_US") == "en")
        #expect(TranscriptionPipelineLanguage.translationCode("zh_TW") == "zh-Hant")
        #expect(TranscriptionPipelineLanguage.translationCode("zh-Hant-HK") == "zh-Hant")
        #expect(TranscriptionPipelineLanguage.translationCode("zh_CN") == "zh-Hans")
        #expect(TranscriptionPipelineLanguage.translationCode("pt-BR") == "pt")
    }

    @Test func withoutAnyWayToKnowTheSpokenLanguageTheTranslationStepFailsAskingForIt() async {
        let doubles = Doubles(); doubles.detected = nil
        var options = onOptions; options.engine = .apple
        let pipeline = TranscriptionPipeline(options: options)
        await pipeline.start(options: options, dependencies: doubles.dependencies).value
        let reason = FL("没有检测到语音所用的语言，请先在“语言”中选择语音语言，再重试翻译。")
        #expect(pipeline.state.outcome == .failed(.translate, reason: reason))
        #expect(doubles.translateRequests.isEmpty)  // the engine was never asked
        #expect(pipeline.message == FL("翻译这一步失败：\(reason)") + "\n" + FL("转写字幕已保存并加载：\("Movie.ai.auto.srt")"))
        // The retry with a chosen language goes through.
        options.spokenLanguage = "en"
        await pipeline.startTranslationOnly(options: options, dependencies: doubles.dependencies)?.value
        #expect(doubles.translateRequests.last?.sourceLanguage == "en")
        #expect(pipeline.state.outcome == .finished)
    }

    // MARK: Window growth, detected language, hints

    @Test func aWindowGrowsToItsContentNeverShrinksAndStopsAtNinetyTwoPercent() {
        #expect(FlayerUtilityWindows.grownHeight(current: 520, needed: 640, visibleHeight: 1000) == 640)
        #expect(FlayerUtilityWindows.grownHeight(current: 640, needed: 500, visibleHeight: 1000) == 640)  // never shrinks
        #expect(FlayerUtilityWindows.grownHeight(current: 520, needed: 2000, visibleHeight: 1000) == 920)  // 92 % of the visible height
        #expect(FlayerUtilityWindows.grownHeight(current: 960, needed: 2000, visibleHeight: 1000) == 960)  // already taller: stays
        #expect(FlayerUtilityWindows.grownHeight(current: 520, needed: nil, visibleHeight: 1000) == 520)
        #expect(FlayerUtilityWindows.grownHeight(current: 520, needed: 520, visibleHeight: 1000) == 520)
    }

    @Test func whisperCLIsAutoDetectedLanguageIsReadFromItsDiagnostics() {
        let text = "whisper_init_state: kv self size = 3.1 MB\nwhisper_full_with_state: auto-detected language: en (p = 0.977622)\nmore"
        #expect(WhisperCLITranscriber.detectedLanguage(inDiagnostics: text) == "en")
        #expect(WhisperCLITranscriber.detectedLanguage(inDiagnostics: "whisper_full_with_state: auto-detected language: zh (p = 0.5)") == "zh")
        #expect(WhisperCLITranscriber.detectedLanguage(inDiagnostics: "no such line") == nil)
        #expect(WhisperCLITranscriber.detectedLanguage(inDiagnostics: "auto-detected language: (p = 0.5)") == nil)
    }

    @Test func theWhisperHintSpeaksOfTheModelOnlyAndNoLongerOfInstallingWhisperCpp() {
        let hint = BackendToolLocator.status().first { $0.name == "whisper-cli" }?.installationHint ?? ""
        #expect(hint == FL("选择或下载一个 Whisper 模型"))
        #expect(!hint.contains("安装") && !hint.lowercased().contains("install"))
    }
}

// MARK: - The translation step on the real controller

private actor StubTranslator: SubtitleTextTranslating {
    let gate: PipelineCheckpoint?
    let fail: Bool
    init(gate: PipelineCheckpoint? = nil, fail: Bool = false) { self.gate = gate; self.fail = fail }
    func translate(_ text: String, sourceLanguage: String, targetLanguage: String) async throws -> String {
        try await gate?.suspendUntilCancellation()
        if fail { throw SubtitleTranslationError.http(401) }
        return "译：" + text  // l10n-ignore
    }
}

private final class MemoryCredentials: TranslationCredentialStoring {
    var values: [String: String] = [:]
    func token(for account: String) throws -> String? { values[account] }
    func setToken(_ token: String?, for account: String) throws { values[account] = token }
}

@Suite("AI transcription pipeline translation step", .serialized)
@MainActor
struct TranscriptionPipelineTranslationTests {
    private func transcript() throws -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-PipelineT-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Movie.ai.auto.srt")
        try "1\n00:00:00,000 --> 00:00:02,000\nHello\n\n2\n00:00:02,000 --> 00:00:04,000\nWorld\n".write(to: file, atomically: true, encoding: .utf8)
        return (folder, file)
    }

    private func controller(_ translator: StubTranslator, loaded: @escaping @MainActor (URL) -> Void = { _ in }) -> FlayerTranslationController {
        let controller = FlayerTranslationController(model: FlayerPlayerModel(), configuration: .init(persistentCacheEnabled: false),
                                                     credentials: MemoryCredentials(), loadOutput: { loaded($0) }, mediaIdentity: { "m" })
        controller.translatorFactory = { _, _, _ in translator }
        return controller
    }

    @Test(arguments: [false, true], [false, true])
    func stagedPersistentTranslationCacheRequiresHistoryAtStartAndNow(historyAtStart: Bool, historyNow: Bool) async throws {
        let (folder, file) = try transcript()
        defer { try? FileManager.default.removeItem(at: folder) }
        for preference in [false, true] {
            let cache = folder.appendingPathComponent(preference ? "enabled" : "disabled", isDirectory: true)
            let service = FlayerTranslationController(model: FlayerPlayerModel(),
                configuration: .init(persistentCacheEnabled: preference, cacheDirectory: cache), credentials: MemoryCredentials())
            service.translatorFactory = { _, _, _ in StubTranslator() }
            let request = TranscriptionTranslationRequest(source: file, sourceLanguage: "en", targetLanguage: "fr",
                                                          engine: .deepLX, mode: .bilingual)
            let persist = PlaybackTranscriptionJob.permitsPersistentTranslationCache(historyAtStart: historyAtStart, historyNow: historyNow)
            let id = try service.startTranscriptionTranslation(request, persistHistory: persist, loadOutput: { _ in })
            await service.waitForTranslation(id)
            let job = try #require(service.model.translationJobs.first { $0.id == id })
            guard case .finished = job.state else { Issue.record("The staged job must finish"); return }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
            #expect(files.filter { $0.hasSuffix(".cache") }.count == (preference && historyAtStart && historyNow ? 2 : 0))
        }
    }

    @Test func theRealControllerTranslatesTheKeptFileAndLoadsItsOutputByItsOwnPath() async throws {
        let (folder, file) = try transcript()
        defer { try? FileManager.default.removeItem(at: folder) }
        var loaded: URL?
        let service = controller(StubTranslator()) { loaded = $0 }
        var reported: [Double] = []
        let output = try await TranscriptionPipelineTranslation.run(
            .init(source: file, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual),
            progress: { reported.append($0) }, using: service)
        #expect(output.translatedLines == 2)
        #expect(loaded == output.output)  // attached by the controller, not by the pipeline
        #expect(output.output.deletingLastPathComponent() == file.deletingLastPathComponent())
        #expect(FileManager.default.fileExists(atPath: file.path))  // the source stays
        #expect(reported.last == 1)
    }

    @Test func aFailedJobThrowsItsHumanMessageAndTheKeptFileStays() async throws {
        let (folder, file) = try transcript()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = controller(StubTranslator(fail: true))
        do {
            _ = try await TranscriptionPipelineTranslation.run(
                .init(source: file, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .translatedOnly),
                progress: { _ in }, using: service)
            Issue.record("The job should have failed")
        } catch let error as FlayerError {
            #expect(error.message == FL("翻译凭证无效或无权限，请检查 Token。"))
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func cancellingTheStepCancelsTheControllersJob() async throws {
        let (folder, file) = try transcript()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = PipelineCheckpoint()
        let service = controller(StubTranslator(gate: gate))
        let task = Task { @MainActor in
            try await TranscriptionPipelineTranslation.run(
                .init(source: file, sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual),
                progress: { _ in }, using: service)
        }
        await gate.waitForEntry()
        #expect(service.model.translationJobs.contains { $0.state == .running })
        task.cancel()
        let outcome = await task.result
        if case .success = outcome { Issue.record("A cancelled step must not succeed") }
        #expect(service.model.translationJobs.first?.state == .cancelled)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aStartThatTheControllerRefusesIsTheStepsFailure() async throws {
        let service = controller(StubTranslator())
        do {
            _ = try await TranscriptionPipelineTranslation.run(
                .init(source: URL(fileURLWithPath: "/nonexistent/x.srt"), sourceLanguage: "en", targetLanguage: "zh-Hans", engine: .deepLX, mode: .bilingual),
                progress: { _ in }, using: service)
            Issue.record("Should have thrown")
        } catch let error as FlayerError {
            #expect(error.message == FL("找不到要翻译的本地字幕文件。"))
        }
    }
}
