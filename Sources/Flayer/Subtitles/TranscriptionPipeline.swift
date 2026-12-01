import Foundation

/// The steps of the one-click "transcribe, then translate" job, in order.
enum TranscriptionStep: Int, CaseIterable, Sendable {
    case extractAudio, transcribe, translate
}

/// Where one step stands.
enum TranscriptionStepStatus: Equatable, Sendable {
    case waiting
    /// Running; the fraction and any details the step can report.
    case running(Double?, detail: TranscriptionProgressDetail? = nil)
    /// Finished; `count` is the number of lines for the transcription and the number of translated lines for the translation.
    case done(count: Int?)
    case failed
    case cancelled
}

/// How a run ended.
enum TranscriptionOutcome: Equatable, Sendable {
    case finished
    /// The step that failed and the reason in the words the person sees.
    case failed(TranscriptionStep, reason: String)
    /// The step that was running when the person cancelled.
    case cancelled(TranscriptionStep)
}

/// What the person chose for a run: the options of the panel.
struct TranscriptionPipelineOptions: Equatable, Sendable {
    /// Translate the transcript after it is written. Off: the pipeline does exactly what the panel did before it existed.
    var translates = false
    var targetLanguage = "zh-Hans"
    var mode: FlayerTranslationMode = .bilingual
    var engine: FlayerTranslationEngine = .apple
    var speechEngine: TranscriptVariant.Engine = .whisper
    /// The language the person chose for the speech ("auto" for none), or the one the speech engine is run with.
    var spokenLanguage = "auto"
    /// The speech engine reports audio extraction as the first tenth of its progress (whisper-cli through ffmpeg).
    var separatesAudioExtraction = true
    var quality: TranscriptionQuality = .balanced
    var promptDigest: String?
}

/// What the transcription step hands over.
struct TranscriptionOutput: Sendable {
    var cues: [SubtitleCue]
    /// The language the speech engine detected when it was run with "auto" and says so; nil otherwise.
    var detectedLanguage: String?
    /// A remark about the run the person should see (VAD was not used); nil when there is none.
    var note: String?
    var whisperSummary: WhisperRunSummary? = nil
}

/// What the translation step is asked to do.
struct TranscriptionTranslationRequest: Equatable, Sendable {
    var source: URL
    var sourceLanguage: String
    var targetLanguage: String
    var engine: FlayerTranslationEngine
    var mode: FlayerTranslationMode
}

/// What a finished translation step hands back.
struct TranscriptionTranslationOutput: Equatable, Sendable {
    var output: URL
    var translatedLines: Int
    /// Notes of the job (lines that kept their text, a track that was not loaded); shown after the closing line.
    var warnings: [String]
}

/// The pure state of a run: the three steps, the files that exist, and how it ended. Every change is one of the methods below;
/// nothing here touches a file, a process or the network.
struct TranscriptionPipelineState: Equatable, Sendable {
    var translates: Bool
    var steps: [TranscriptionStep: TranscriptionStepStatus]
    var outcome: TranscriptionOutcome?
    /// The transcript that was written (kept whatever happens afterwards) and whether it was loaded into the player.
    var transcriptFile: URL?
    var transcriptLoaded = false
    var translatedFile: URL?
    var lineCount = 0
    var detectedLanguage: String?
    var note: String?
    var whisperSummary: WhisperRunSummary?
    var warnings: [String] = []

    var audioProgressDetail: TranscriptionProgressDetail? {
        guard case .running(_, let detail) = steps[.extractAudio] else { return nil }
        return detail
    }

    /// The steps shown, in order: with a translation all three (the first only when the engine reports it), else the transcription alone.
    var visibleSteps: [TranscriptionStep] {
        translates ? TranscriptionStep.allCases.filter { steps[$0] != nil } : [.transcribe]
    }

    init(translates: Bool, separatesAudioExtraction: Bool) {
        self.translates = translates
        var steps: [TranscriptionStep: TranscriptionStepStatus] = [.transcribe: .waiting]
        if separatesAudioExtraction { steps[.extractAudio] = .waiting }
        if translates { steps[.translate] = .waiting }
        self.steps = steps
    }

    var isFinished: Bool { outcome != nil }
    var failedStep: TranscriptionStep? { if case .failed(let step, _) = outcome { return step } else { return nil } }

    // MARK: Events

    /// The run starts: the first step is running.
    mutating func begin() {
        outcome = nil; transcriptFile = nil; transcriptLoaded = false; translatedFile = nil; lineCount = 0
        detectedLanguage = nil; note = nil; whisperSummary = nil; warnings = []
        for step in steps.keys { steps[step] = .waiting }
        if steps[.extractAudio] != nil {
            steps[.extractAudio] = .running(nil, detail: .init(phase: .preparing))
        } else {
            steps[.transcribe] = .running(0)
        }
    }

    mutating func audioExtractionProgress(_ fraction: Double?, detail: TranscriptionProgressDetail) {
        guard case .running = steps[.extractAudio] else { return }
        steps[.extractAudio] = .running(fraction.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }, detail: detail)
    }

    /// Progress of the speech engine, 0...1 over the whole of its work. With separate extraction the first tenth is the audio.
    mutating func transcriptionProgress(_ value: Double) {
        let value = min(max(value, 0), 1)
        guard steps[.transcribe] != nil else { return }
        if steps[.extractAudio] != nil {
            if value < Self.extractionShare {
                guard case .running = steps[.extractAudio] else { return }
                steps[.extractAudio] = .running(value / Self.extractionShare, detail: audioProgressDetail)
            } else {
                steps[.extractAudio] = .done(count: nil)
                steps[.transcribe] = .running((value - Self.extractionShare) / (1 - Self.extractionShare))
            }
        } else {
            steps[.transcribe] = .running(value)
        }
    }

    /// The share of the speech engine's progress that stands for audio extraction.
    static let extractionShare = 0.1

    mutating func transcribed(_ output: TranscriptionOutput) {
        lineCount = output.cues.count
        detectedLanguage = output.detectedLanguage
        note = output.note
        whisperSummary = output.whisperSummary
        if steps[.extractAudio] != nil { steps[.extractAudio] = .done(count: nil) }
        steps[.transcribe] = .running(1)
    }

    mutating func transcriptSaved(_ url: URL) { transcriptFile = url }

    mutating func transcriptLoaded(_ url: URL, attached: Bool = true) {
        transcriptFile = url; transcriptLoaded = attached
        steps[.transcribe] = .done(count: lineCount)
    }

    /// The translation step starts (or restarts on the kept transcript).
    mutating func beginTranslation() {
        outcome = nil; translatedFile = nil; warnings = []
        steps[.translate] = .running(0)
    }

    mutating func translationProgress(_ value: Double) {
        guard case .running = steps[.translate] else { return }
        steps[.translate] = .running(min(max(value, 0), 1))
    }

    mutating func translated(_ output: TranscriptionTranslationOutput) {
        translatedFile = output.output
        warnings = output.warnings
        steps[.translate] = .done(count: output.translatedLines)
        outcome = .finished
    }

    /// The run ends without a translation (the switch is off).
    mutating func finishedWithoutTranslation() { outcome = .finished }

    mutating func fail(_ step: TranscriptionStep, reason: String) {
        outcome = .failed(step, reason: reason)
        switch step {
        case .extractAudio:
            steps[.extractAudio] = .failed
        case .transcribe:
            if steps[.extractAudio] != nil, case .running = steps[.extractAudio] ?? .waiting { steps[.extractAudio] = .done(count: nil) }
            steps[.transcribe] = .failed
        case .translate:
            steps[.translate] = .failed
        }
    }

    /// The step that is running now (the one a cancel stops); the first step when none is.
    var runningStep: TranscriptionStep {
        TranscriptionStep.allCases.first { if case .running = steps[$0] ?? .waiting { return true } else { return false } } ?? .transcribe
    }

    mutating func cancel() {
        let step = runningStep
        outcome = .cancelled(step)
        steps[step] = .cancelled
    }
}

// MARK: - Messages

/// The sentences a run ends with. Pure; the texts go through the translation tables.
enum TranscriptionPipelineMessages {
    /// "<step> failed: <reason>" and, on a line of its own, what was kept when something was written before the failure.
    static func failure(step: TranscriptionStep, reason: String, state: TranscriptionPipelineState) -> String {
        let head: String
        switch step {
        case .extractAudio: head = FL("提取音频这一步失败：\(reason)")
        case .transcribe: head = FL("转写这一步失败：\(reason)")
        case .translate: head = FL("翻译这一步失败：\(reason)")
        }
        return [head, kept(state)].compactMap { $0 }.joined(separator: "\n")
    }

    /// What the cancel left behind, after the plain "Canceled".
    static func cancelled(state: TranscriptionPipelineState) -> String {
        [FL("已取消"), kept(state)].compactMap { $0 }.joined(separator: "\n")
    }

    /// The closing line of a finished run and the notes of the translation job under it.
    static func finished(state: TranscriptionPipelineState) -> String {
        let name = (state.translatedFile ?? state.transcriptFile)?.lastPathComponent ?? ""
        let head = state.translatedFile != nil ? FL("完成：\(state.lineCount) 句，已翻译并保存到 \(name)") : FL("完成：\(state.lineCount) 句，已保存到 \(name)")
        return ([head] + [state.note].compactMap { $0 } + state.warnings).joined(separator: "\n")
    }

    /// What exists on disk after a stop: the written transcript, loaded or not. nil when nothing was written.
    static func kept(_ state: TranscriptionPipelineState) -> String? {
        guard state.translates, let file = state.transcriptFile else { return nil }
        return state.transcriptLoaded ? FL("转写字幕已保存并加载：\(file.lastPathComponent)") : FL("转写字幕已保存：\(file.lastPathComponent)")
    }

    /// The text a thrown error stands for: a `FlayerError`'s message, else the error's own description.
    static func reason(_ error: Error) -> String {
        if let error = error as? DriveFileBodyFailure { return reason(error.flayerError) }
        if let error = error as? FlayerError {
            if DriveFileBodyFailure.isBodyFailure(error), let detail = error.detail, !detail.isEmpty {
                return error.message + "\n" + detail
            }
            return error.message
        }
        return error.localizedDescription
    }
}

// MARK: - Source language

enum TranscriptionPipelineLanguage {
    /// The language code the translation uses for what a speech engine or the panel calls a language: the first part of a locale
    /// identifier, Chinese split into the two scripts.
    static func translationCode(_ code: String) -> String {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        guard let first = parts.first?.lowercased(), !first.isEmpty else { return code }
        if first == "zh" {
            let rest = parts.dropFirst().map { $0.lowercased() }
            if rest.contains("hant") || rest.contains("tw") || rest.contains("hk") || rest.contains("mo") { return "zh-Hant" }
            return "zh-Hans"
        }
        return first
    }

    /// The source language of the translation (the rule of the spec): the language the person chose; with "auto" the language the
    /// speech engine detected; else the engine's own detection when it has one ("auto"); else nil (the person must choose).
    static func source(spoken: String, detected: String?, engine: FlayerTranslationEngine) -> String? {
        if !AppleSpeechTranscriber.requiresLanguage(spoken) { return translationCode(spoken) }
        if let detected, !AppleSpeechTranscriber.requiresLanguage(detected) { return translationCode(detected) }
        switch engine {
        case .deepLX, .openAICompatible: return "auto"
        case .apple: return nil
        }
    }

    static func sameLanguageFailure(source: String, target: String) -> String? {
        let sourceCode = translationCode(source), targetCode = translationCode(target)
        guard !sourceCode.isEmpty, sourceCode != "auto", sourceCode == targetCode else { return nil }
        let locale = Locale(identifier: FlayerL10n.current.rawValue)
        let sourceName = locale.localizedString(forIdentifier: sourceCode) ?? sourceCode
        let targetName = locale.localizedString(forIdentifier: targetCode) ?? targetCode
        let reason = FL("源语言（\(sourceName)）与目标语言（\(targetName)）相同，请选择其他目标语言。")
        // Whisper reports Chinese without a script, so it is taken as Simplified; say why a Traditional transcript is refused.
        return sourceCode == "zh-Hans" ? reason + " " + FL("中文按简体处理；繁体文字稿无法在这里转换为简体。") : reason
    }
}

// MARK: - The run

struct TranscriptionProgressReporter: Sendable {
    enum Event: Sendable {
        case speech(Double)
        case audio(Double?, TranscriptionProgressDetail)
    }

    let send: @Sendable (Event) -> Void

    func callAsFunction(_ fraction: Double) { send(.speech(fraction)) }
    func audio(_ fraction: Double?, _ detail: TranscriptionProgressDetail) { send(.audio(fraction, detail)) }
}

/// What the pipeline needs from the outside. The panel fills it with the real transcriber, the cache folder, the player and the
/// translation controller; tests fill it with doubles.
struct TranscriptionPipelineDependencies {
    /// Runs the speech engine. Reports the fraction of its whole work and the audio extraction detail.
    var transcribe: @Sendable (_ progress: TranscriptionProgressReporter) async throws -> TranscriptionOutput
    /// Stops the speech engine (a running process); the awaited call also sees the task's cancellation.
    var cancelTranscription: @Sendable () -> Void
    /// Writes the transcript and returns its file. A half-written file is the writer's to remove.
    var writeTranscript: @MainActor ([SubtitleCue]) throws -> URL
    /// Loads the written transcript (with its number of lines) into the player.
    var loadTranscript: @MainActor (URL, Int) async throws -> Void
    /// Runs the translation of a file to its end and returns the written file. Cancelling the task stops the job.
    var translate: @MainActor (TranscriptionTranslationRequest, _ progress: @escaping @MainActor (Double) -> Void) async throws -> TranscriptionTranslationOutput
    /// Publishes staged output only after the last cancellable step succeeds.
    var publish: (@MainActor (TranscriptionPipelineState, TranscriptionPipelineOptions, Int?) throws -> Void)? = nil
    var discardStaging: (@MainActor () -> Void)? = nil
    var transcriptIsAttached: (@MainActor () -> Bool)? = nil
}

/// The one-click job: extract audio, transcribe, translate. A state machine over `TranscriptionPipelineState` with injected
/// doubles. A file that was written is never removed here, whatever happens afterwards.
@MainActor
final class TranscriptionPipeline {
    private(set) var state: TranscriptionPipelineState
    private(set) var message: String?
    private var task: Task<Void, Never>?
    private var cancelTranscription: (@Sendable () -> Void)?
    /// Called after every change of state or message.
    var onChange: (@MainActor () -> Void)?

    init(options: TranscriptionPipelineOptions) {
        state = TranscriptionPipelineState(translates: options.translates, separatesAudioExtraction: options.separatesAudioExtraction)
    }

    var isRunning: Bool { task != nil }

    /// Starts a whole run. Returns the task so a caller can wait for it.
    @discardableResult
    func start(options: TranscriptionPipelineOptions, dependencies: TranscriptionPipelineDependencies) -> Task<Void, Never> {
        if let task { return task }
        let running = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(options: options, dependencies: dependencies)
        }
        task = running
        return running
    }

    /// Runs the translation step alone on the transcript that was kept (the retry after a failed translation). Does nothing without one.
    @discardableResult
    func startTranslationOnly(options: TranscriptionPipelineOptions, dependencies: TranscriptionPipelineDependencies) -> Task<Void, Never>? {
        guard state.transcriptFile != nil, !isRunning else { return nil }
        let running = Task { @MainActor [weak self] in
            guard let self else { return }
            self.cancelTranscription = dependencies.cancelTranscription
            await self.translateStep(options: options, dependencies: dependencies)
            self.cancelTranscription = nil
            self.task = nil
            self.changed()
        }
        task = running
        return running
    }

    /// Stops the run. Files already written stay.
    func cancel() {
        guard isRunning else { return }
        task?.cancel()
        cancelTranscription?()
    }

    func cancelAndWait() async {
        let running = task
        cancel()
        await running?.value
    }

    func forgetDeletedResults(_ urls: Set<URL>) {
        func wasDeleted(_ file: URL?) -> Bool {
            guard let file else { return false }
            let canonical = file.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(file.lastPathComponent)
            return urls.contains(canonical)
        }
        var changedFiles = false
        if wasDeleted(state.transcriptFile) {
            state.transcriptFile = nil
            state.transcriptLoaded = false
            changedFiles = true
        }
        if wasDeleted(state.translatedFile) {
            state.translatedFile = nil
            changedFiles = true
        }
        if changedFiles { changed() }
    }

    var canRetryTranslation: Bool { !isRunning && state.translates && state.transcriptFile != nil && state.failedStep == .translate }

    private func changed() { onChange?() }

    private func run(options: TranscriptionPipelineOptions, dependencies: TranscriptionPipelineDependencies) async {
        defer { cancelTranscription = nil; task = nil; changed() }
        cancelTranscription = dependencies.cancelTranscription
        state = TranscriptionPipelineState(translates: options.translates, separatesAudioExtraction: options.separatesAudioExtraction)
        if options.speechEngine == .apple, AppleSpeechTranscriber.requiresLanguage(options.spokenLanguage) {
            return stop(AITranscriberError.spokenLanguageRequired, in: .transcribe, options: options, discardStaging: nil)
        }
        state.begin(); message = nil; changed()

        // Extract audio + transcribe (the speech engine does both).
        let output: TranscriptionOutput
        let reports = AsyncStream<TranscriptionProgressReporter.Event>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let progress = TranscriptionProgressReporter { reports.continuation.yield($0) }
        let observeProgress = Task { @MainActor in
            for await report in reports.stream {
                switch report {
                case .speech(let fraction): state.transcriptionProgress(fraction)
                case .audio(let fraction, let detail): state.audioExtractionProgress(fraction, detail: detail)
                }
                changed()
            }
        }
        do {
            output = try await dependencies.transcribe(progress)
        } catch {
            reports.continuation.finish()
            await observeProgress.value
            return stop(error, in: failingStep(for: error), options: options, discardStaging: dependencies.discardStaging)
        }
        reports.continuation.finish()
        await observeProgress.value
        if Task.isCancelled {
            return stop(CancellationError(), in: state.runningStep, options: options, discardStaging: dependencies.discardStaging)
        }
        guard !output.cues.isEmpty else {
            // Nothing was said: nothing is written (today's behaviour). With a translation the step list says where it stopped.
            state.transcribed(output)
            if options.translates { state.fail(.transcribe, reason: FL("没有识别出语音")); message = TranscriptionPipelineMessages.failure(step: .transcribe, reason: FL("没有识别出语音"), state: state) }
            else { state.outcome = .finished; message = FL("没有识别出语音") }
            return
        }
        state.transcribed(output); changed()

        // The transcript is written and loaded, as it always was.
        let file: URL
        do {
            file = try dependencies.writeTranscript(output.cues)
            state.transcriptSaved(file)
            try Task.checkCancellation()
            try await dependencies.loadTranscript(file, output.cues.count)
            state.transcriptLoaded(file, attached: dependencies.transcriptIsAttached?() ?? true)
            try Task.checkCancellation()
            if !options.translates { try dependencies.publish?(state, options, nil) }
        } catch {
            return stop(error, in: .transcribe, options: options, discardStaging: dependencies.discardStaging)
        }
        guard options.translates else {
            state.finishedWithoutTranslation()
            message = TranscriptionPipelineMessages.finished(state: state)
            return
        }
        changed()
        await translateStep(options: options, dependencies: dependencies)
    }

    private func translateStep(options: TranscriptionPipelineOptions, dependencies: TranscriptionPipelineDependencies) async {
        defer { changed() }
        guard let file = state.transcriptFile else { return }
        state.beginTranslation(); message = nil; changed()
        do {
            guard let source = TranscriptionPipelineLanguage.source(spoken: options.spokenLanguage, detected: state.detectedLanguage, engine: options.engine) else {
                throw FlayerError(category: .translationInvalidResponse,
                                  message: FL("没有检测到语音所用的语言，请先在“语言”中选择语音语言，再重试翻译。"))
            }
            if let reason = TranscriptionPipelineLanguage.sameLanguageFailure(source: source, target: options.targetLanguage) {
                throw FlayerError(category: .translationInvalidResponse, message: reason)
            }
            let request = TranscriptionTranslationRequest(source: file, sourceLanguage: source, targetLanguage: options.targetLanguage,
                                                          engine: options.engine, mode: options.mode)
            let output = try await dependencies.translate(request) { [weak self] value in
                guard let self, !self.state.isFinished else { return }
                self.state.translationProgress(value); self.changed()
            }
            try Task.checkCancellation()
            var complete = state
            complete.translated(output)
            try dependencies.publish?(complete, options, output.translatedLines)
            state = complete
            message = TranscriptionPipelineMessages.finished(state: state)
        } catch {
            stop(error, in: .translate, options: options, discardStaging: dependencies.discardStaging)
            // The recognition itself succeeded and cost the most; a failed translation must not lose it.
            if case .failed? = state.outcome { publishRecognition(options: options, dependencies: dependencies) }
        }
    }

    /// Publishes the transcript without a translation, as the variant of a run that does not translate.
    private func publishRecognition(options: TranscriptionPipelineOptions, dependencies: TranscriptionPipelineDependencies) {
        guard let publish = dependencies.publish, state.transcriptFile != nil else { return }
        var recognition = options
        recognition.translates = false
        var raw = state
        raw.translatedFile = nil
        try? publish(raw, recognition, nil)
    }

    /// Which step a failure of the transcription call belongs to: no audio track is the extraction, anything else the transcription.
    private func failingStep(for error: Error) -> TranscriptionStep {
        if state.steps[.extractAudio] != nil {
            if error is AudioExtractionError || DriveFileBodyFailure.isBodyFailure(error) { return .extractAudio }
            if case AITranscriberError.noAudioTrack = error { return .extractAudio }
        }
        return .transcribe
    }

    private func stop(_ error: Error, in step: TranscriptionStep, options: TranscriptionPipelineOptions,
                      discardStaging: (@MainActor () -> Void)?) {
        if Self.isCancellation(error) || Task.isCancelled {
            state.cancel()
            if let discardStaging {
                discardStaging()
                state.transcriptFile = nil
                state.translatedFile = nil
                state.transcriptLoaded = false
            }
            message = options.translates ? TranscriptionPipelineMessages.cancelled(state: state) : FL("已取消")
            return
        }
        let reason = TranscriptionPipelineMessages.reason(error)
        state.fail(step, reason: reason)
        // Without the translation the panel keeps its earlier wording.
        message = options.translates ? TranscriptionPipelineMessages.failure(step: step, reason: reason, state: state) : FL("识别失败：\(reason)")
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case AITranscriberError.cancelled = error { return true }
        return false
    }
}
