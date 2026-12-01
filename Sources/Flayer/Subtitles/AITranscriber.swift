import Foundation
import AVFoundation
import Speech
import CoreMedia

// MARK: - Protocol

/// Pluggable speech-to-text provider used for AI subtitle generation.
///
/// The shipped macOS implementation uses Apple's Speech framework
/// (SFSpeechRecognizer, and SpeechAnalyzer on macOS 26+). A Whisper backend can
/// be plugged in later (see WhisperModelLayout) without touching the controller.
public protocol AITranscriber: AnyObject {
    var identifier: String { get }
    var displayName: String { get }
    var isAvailable: Bool { get }
    func transcribe(mediaURL: URL,
                    language: String,
                    progress: ((Double) -> Void)?) async throws -> [SubtitleCue]
    func transcribe(audioURL: URL,
                    language: String,
                    progress: ((Double) -> Void)?) async throws -> [SubtitleCue]
    func cancel()
}

public extension AITranscriber {
    func transcribe(audioURL: URL,
                    language: String,
                    progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        try await transcribe(mediaURL: audioURL, language: language, progress: progress)
    }

    func cancel() {}
}

/// Progress can arrive from the engine's worker or an Apple Speech callback.
struct SpeechProgress: @unchecked Sendable {
    let report: ((Double) -> Void)?

    func callAsFunction(_ fraction: Double) { report?(fraction) }
}

public enum AITranscriberError: LocalizedError {
    case notAuthorized
    case unavailable
    case onDeviceModelUnavailable
    case spokenLanguageRequired
    case noAudioTrack
    case modelNotFound(String)
    case cancelled
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Speech recognition permission was denied. Grant it in System Settings > Privacy & Security > Speech Recognition."
        case .unavailable:
            return "Speech recognition is not available for the selected language."
        case .onDeviceModelUnavailable:
            return FL("这台 Mac 没有所选语言的本机语音识别模型，Apple 语音识别无法使用。请改用 Whisper。")
        case .spokenLanguageRequired:
            return FL("Apple 语音无法自动检测语言，请先选择视频中所说的语言。")
        case .noAudioTrack:
            return "The media file has no audio track to transcribe."
        case .modelNotFound(let path):
            return "Whisper model not found at " + path
        case .cancelled:
            return "Transcription cancelled"
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Whisper model layout

/// Where optional whisper.cpp models live. There is no third-party-dependency-free
/// equivalent of whisper.cpp for macOS inside this package, so the app documents the
/// contract and expects an optional module:
///
/// WhisperTranscriber validates that model path and reports modelNotFound until
/// such a backend is added; the rest of the AI pipeline (controller, cue storage,
/// export) is backend independent.
public enum WhisperModelLayout {
    public static let defaultModelDirectory = "~/Library/Application Support/Flayer/Models"
    public static let expectedModelNames = ["ggml-tiny.bin", "ggml-base.bin", "ggml-small.bin", "ggml-medium.bin", "ggml-large-v3.bin"]
    /// The existing consent dialog's standard download and the app's bundled fallback.
    public static let vadModelName = ModelDataLocator.bundledVADFileName
    public static let newestVADModelName = "ggml-silero-v6.2.0.bin"
    /// The name an earlier Flayer used for the VAD model; a file of this name still counts as the VAD model.
    public static let legacyVADModelName = "silero-vad-16k.bin"
    /// The VAD file names in the order they are looked for.
    public static let vadModelNames = [newestVADModelName, vadModelName, legacyVADModelName]

    /// True for a file that is a VAD model and must not be offered as a speech model: the official and the legacy name, and any
    /// other `ggml-silero*` conversion the user put in the folder.
    public static func isVADModelFile(_ fileName: String) -> Bool {
        vadModelNames.contains(fileName) || fileName.hasPrefix("ggml-silero")
    }

    /// True for a file that can be a speech model: a `.bin` file that is not a VAD model (a `.partial` download is not).
    public static func isSpeechModelFile(_ fileName: String) -> Bool {
        fileName.hasSuffix(".bin") && !fileName.hasPrefix(".") && !isVADModelFile(fileName)
    }

    /// The models folder as a URL (the default directory with `~` expanded).
    public static var defaultModelFolder: URL {
        FlayerStorageLocations.applicationSupport.appendingPathComponent("Models", isDirectory: true)
    }

    /// The first usable VAD model in this folder, in preferred-name order.
    public static func existingVADModel(in folder: URL) -> URL? {
        WhisperVADResolver.model(in: folder, allowsOtherNames: true)
    }
}

/// Placeholder Whisper backend. Keeps the AITranscriber contract ready for a
/// future optional whisper.cpp/Metal module without adding a SwiftPM dependency.
public final class WhisperTranscriber: AITranscriber {
    public let identifier = "whisper.cpp"
    public var displayName: String { "Whisper (optional module)" }
    public var modelURL: URL?
    private var cliTranscriber: WhisperCLITranscriber?

    public init(modelURL: URL? = nil) {
        if let modelURL {
            self.modelURL = modelURL
        } else {
            let candidate = WhisperModelLayout.defaultModelFolder.appendingPathComponent("ggml-base.bin")
            self.modelURL = FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
    }

    public var isAvailable: Bool {
        guard let modelURL else { return false }
        return makeRunner(modelURL: modelURL).isAvailable
    }

    public func transcribe(mediaURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        try await makeCLI().transcribe(mediaURL: mediaURL, language: language, progress: progress)
    }

    public func transcribe(audioURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        try await makeCLI().transcribe(audioURL: audioURL, language: language, progress: progress)
    }

    private func makeCLI() throws -> WhisperCLITranscriber {
        guard let modelURL else {
            throw AITranscriberError.modelNotFound(WhisperModelLayout.defaultModelDirectory)
        }
        let transcriber = makeRunner(modelURL: modelURL)
        cliTranscriber?.cancel()
        cliTranscriber = transcriber
        return transcriber
    }

    private func makeRunner(modelURL: URL) -> WhisperCLITranscriber {
        WhisperCLITranscriber(modelURL: modelURL, vad: .automatic, vadResolver: .current)
    }
}

extension WhisperTranscriber {
    public func cancel() { cliTranscriber?.cancel() }
}

// MARK: - Apple Speech transcriber

/// Apple Speech framework based transcriber. On macOS 26+ it prefers the modern
/// SpeechAnalyzer/SpeechTranscriber pipeline (on-device, no streaming server),
/// otherwise it uses on-device SFSpeechRecognizer on the extracted WAV.
public final class AppleSpeechTranscriber: AITranscriber, @unchecked Sendable {
    struct LegacyRecognizer {
        let isAvailable: Bool
        let supportsOnDeviceRecognition: Bool
        let recognitionTask: (SFSpeechURLRecognitionRequest, @escaping (SFSpeechRecognitionResult?, Error?) -> Void) -> (() -> Void)?
    }

    public let identifier = "apple.speech"
    public var displayName: String { "Apple Speech (on-device)" }

    private let makeLegacyRecognizer: (Locale) -> LegacyRecognizer?
    private let job = AppleSpeechJob()

    public convenience init() {
        self.init { locale in
            guard let recognizer = SFSpeechRecognizer(locale: locale) else { return nil }
            return LegacyRecognizer(isAvailable: recognizer.isAvailable,
                                    supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition) { request, handler in
                let task = recognizer.recognitionTask(with: request, resultHandler: handler)
                return { task.cancel() }
            }
        }
    }

    init(makeLegacyRecognizer: @escaping (Locale) -> LegacyRecognizer?) {
        self.makeLegacyRecognizer = makeLegacyRecognizer
    }

    public var isAvailable: Bool {
        if SFSpeechRecognizer.authorizationStatus() == .denied { return false }
        return !SFSpeechRecognizer.supportedLocales().isEmpty
    }

    public func transcribe(mediaURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        _ = try Self.locale(for: language)
        let observer = SpeechProgress(report: progress)
        return try await job.run {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Speech-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let audioURL = folder.appendingPathComponent("01 audio.wav")
            let source = MediaSource(url: mediaURL, kind: mediaURL.isFileURL ? .file : .url)
            try await AudioExtractor().extract(from: source, to: audioURL, progress: { observer($0 * 0.1) })
            return try await self.recognize(audioURL: audioURL, language: language) { observer(0.1 + $0 * 0.9) }
        }
    }

    public func transcribe(audioURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        _ = try Self.locale(for: language)
        guard audioURL.isFileURL else { throw AITranscriberError.noAudioTrack }
        let observer = SpeechProgress(report: progress)
        return try await job.run {
            try await self.recognize(audioURL: audioURL, language: language, progress: observer.report)
        }
    }

    private func recognize(audioURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        let authorization = try await SpeechAuthorization.request()
        guard authorization == .authorized else { throw AITranscriberError.notAuthorized }
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            return try await transcribeWithLegacyFallback(audioURL: audioURL, language: language, progress: progress) {
                try await ModernSpeechTranscriber.recognize(audioURL: audioURL, language: language, progress: SpeechProgress(report: progress))
            }
        }
        let recognizer = try availableLegacyRecognizer(for: language)
        return try await transcribeLegacy(audioURL: audioURL, recognizer: recognizer, progress: progress)
    }

    func transcribeWithLegacyFallback(audioURL: URL,
                                      language: String,
                                      progress: ((Double) -> Void)?,
                                      transcribeModern: () async throws -> [SubtitleCue]) async throws -> [SubtitleCue] {
        _ = try Self.locale(for: language)
        let modernError: Error?
        do {
            let cues = try await transcribeModern()
            try Task.checkCancellation()
            return cues
        } catch AITranscriberError.cancelled {
            throw AITranscriberError.cancelled
        } catch AITranscriberError.unavailable {
            // The available modern engine could not resolve the requested locale.
            modernError = nil
        } catch is CancellationError {
            throw AITranscriberError.cancelled
        } catch {
            modernError = error
        }

        if Task.isCancelled { throw AITranscriberError.cancelled }
        let recognizer: LegacyRecognizer
        do {
            recognizer = try availableLegacyRecognizer(for: language)
        } catch {
            throw modernError ?? error
        }
        return try await transcribeLegacy(audioURL: audioURL, recognizer: recognizer, progress: progress)
    }

    public func cancel() { job.cancel() }

    // MARK: SFSpeechRecognizer fallback

    func transcribeLegacy(audioURL: URL,
                          language: String,
                          progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        let observer = SpeechProgress(report: progress)
        return try await job.run {
            let recognizer = try self.availableLegacyRecognizer(for: language)
            return try await self.transcribeLegacy(audioURL: audioURL, recognizer: recognizer, progress: observer.report)
        }
    }

    private func availableLegacyRecognizer(for language: String) throws -> LegacyRecognizer {
        let locale = try Self.locale(for: language)
        guard let recognizer = makeLegacyRecognizer(locale) else { throw AITranscriberError.unavailable }
        guard recognizer.supportsOnDeviceRecognition else { throw AITranscriberError.onDeviceModelUnavailable }
        guard recognizer.isAvailable else { throw AITranscriberError.unavailable }
        return recognizer
    }

    private func transcribeLegacy(audioURL: URL,
                                  recognizer: LegacyRecognizer,
                                  progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = true
        let duration = (try? AVAudioFile(forReading: audioURL)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0
        return try await SpeechCallback<[SubtitleCue]>().run { completion in
            let cancel = recognizer.recognitionTask(request) { result, error in
                if let error {
                    completion.finish(.failure(AITranscriberError.failed(error.localizedDescription)))
                    return
                }
                guard let result, result.isFinal, !completion.isFinished else { return }
                if let progress, duration > 0 {
                    let last = result.bestTranscription.segments.last?.timestamp ?? 0
                    progress(min(1, max(0, last / duration)))
                }
                completion.finish(.success(TranscriptionTiming.refine(AppleSpeechTranscriber.cues(from: result.bestTranscription))))
            }
            if cancel == nil { completion.finish(.failure(AITranscriberError.unavailable)) }
            return cancel
        }
    }

    // MARK: Helpers

    static func requiresLanguage(_ language: String) -> Bool {
        let code = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return code.isEmpty || code == "auto"
    }

    static func locale(for language: String) throws -> Locale {
        guard !requiresLanguage(language) else { throw AITranscriberError.spokenLanguageRequired }
        return Locale(identifier: language.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-"))
    }

    /// Merges SFSpeechTranscriptionSegments into readable cue lines.
    static func cues(from transcription: SFTranscription) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var currentText = ""
        var currentStart: Double = 0
        var currentEnd: Double = 0
        var lastSegmentEnd: Double = 0
        func flush() {
            let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                cues.append(SubtitleCue(id: cues.count, start: currentStart, end: max(currentEnd, currentStart + 0.4), text: text))
            }
            currentText = ""
        }
        for segment in transcription.segments {
            let start = segment.timestamp
            let end = segment.timestamp + segment.duration
            let gap = start - lastSegmentEnd
            let tooLong = currentText.count + segment.substring.count > 84
            let sentenceEnded = currentText.count > 18 && (currentText.hasSuffix(".") || currentText.hasSuffix("!") || currentText.hasSuffix("?"))
            if currentText.isEmpty {
                currentStart = start
            } else if gap > 0.8 || tooLong || sentenceEnded {
                currentEnd = lastSegmentEnd
                flush()
                currentStart = start
            }
            if !currentText.isEmpty { currentText += " " }
            currentText += segment.substring
            currentEnd = end
            lastSegmentEnd = end
        }
        if !currentText.isEmpty {
            currentEnd = max(lastSegmentEnd, currentStart + 0.4)
            flush()
        }
        return cues
    }
}

/// Owns the worker so both task cancellation and the explicit Cancel API reach
/// the same operation, including the stages before a Speech task exists.
private final class AppleSpeechJob: @unchecked Sendable {
    private let lock = NSLock()
    private var active: (id: UUID, task: Task<[SubtitleCue], Error>)?

    func run(_ operation: @escaping @Sendable () async throws -> [SubtitleCue]) async throws -> [SubtitleCue] {
        if Task.isCancelled { throw AITranscriberError.cancelled }
        let id = UUID()
        let (task, previous) = lock.withLock {
            let task = Task {
                do {
                    try Task.checkCancellation()
                    let cues = try await operation()
                    try Task.checkCancellation()
                    return cues
                } catch {
                    if error is CancellationError || Task.isCancelled { throw AITranscriberError.cancelled }
                    throw error
                }
            }
            let previous = active?.task
            active = (id, task)
            return (task, previous)
        }
        previous?.cancel()
        defer { lock.withLock { if active?.id == id { active = nil } } }
        return try await withTaskCancellationHandler {
            let cues = try await task.value
            if Task.isCancelled { throw AITranscriberError.cancelled }
            return cues
        } onCancel: {
            task.cancel()
        }
    }

    func cancel() {
        let task = lock.withLock { active?.task }
        task?.cancel()
    }
}

/// Resumes exactly once even when Speech invokes its callback synchronously,
/// delivers a callback after cancellation, or never delivers one at all.
private final class SpeechCallback<Value: Sendable>: @unchecked Sendable {
    private typealias Continuation = CheckedContinuation<Value, Error>
    private enum State {
        case waiting
        case running(Continuation, (() -> Void)?)
        case finished
        case cancelled
    }

    private let lock = NSLock()
    private var state: State = .waiting

    var isFinished: Bool {
        lock.withLock {
            switch state {
            case .waiting, .running: return false
            case .cancelled, .finished: return true
            }
        }
    }

    func run(_ start: (SpeechCallback) -> (() -> Void)?) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = lock.withLock {
                    guard case .waiting = state else { return false }
                    state = .running(continuation, nil)
                    return true
                }
                guard shouldStart else {
                    continuation.resume(throwing: AITranscriberError.cancelled)
                    return
                }
                let cancel = start(self)
                let shouldCancel = lock.withLock {
                    switch state {
                    case .running: state = .running(continuation, cancel)
                    case .cancelled: return true
                    case .waiting, .finished: break
                    }
                    return false
                }
                if shouldCancel { cancel?() }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func finish(_ result: Result<Value, Error>) {
        let continuation: Continuation? = lock.withLock {
            guard case .running(let continuation, _) = state else { return nil }
            state = .finished
            return continuation
        }
        continuation?.resume(with: result)
    }

    private func cancel() {
        let running: (Continuation, (() -> Void)?)? = lock.withLock {
            switch state {
            case .waiting:
                state = .cancelled
                return nil
            case .running(let continuation, let cancel):
                state = .cancelled
                return (continuation, cancel)
            case .cancelled, .finished:
                return nil
            }
        }
        running?.1?()
        running?.0.resume(throwing: AITranscriberError.cancelled)
    }
}

/// Requests Speech recognition authorization on behalf of the transcriber.
private enum SpeechAuthorization {
    static func request() async throws -> SFSpeechRecognizerAuthorizationStatus {
        try Task.checkCancellation()
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined { return current }
        return try await SpeechCallback<SFSpeechRecognizerAuthorizationStatus>().run { completion in
            SFSpeechRecognizer.requestAuthorization { completion.finish(.success($0)) }
            return nil
        }
    }
}

// MARK: - macOS 26 SpeechAnalyzer pipeline

/// Modern on-device speech pipeline (macOS 26+). Uses the time-indexed
/// SpeechTranscriber results to build phrase-level cues.
@available(macOS 26.0, *)
public final class ModernSpeechTranscriber: Sendable {
    private let job = AppleSpeechJob()

    public init() {}

    public func transcribe(audioURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        _ = try AppleSpeechTranscriber.locale(for: language)
        guard SpeechTranscriber.isAvailable else { throw AITranscriberError.unavailable }
        let observer = SpeechProgress(report: progress)
        return try await job.run {
            try await Self.recognize(audioURL: audioURL, language: language, progress: observer)
        }
    }

    fileprivate static func recognize(audioURL: URL, language: String, progress: SpeechProgress) async throws -> [SubtitleCue] {
        let locale = try await Self.resolveLocale(for: language) { requested in
            await SpeechTranscriber.supportedLocale(equivalentTo: requested)
        }
        try Task.checkCancellation()
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        // Install the on-device model if necessary (first run).
        let installed = await SpeechTranscriber.installedLocales
        try Task.checkCancellation()
        if installed.contains(where: { $0.identifier == locale.identifier }) == false {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await request.downloadAndInstall()
                } onCancel: {
                    request.progress.cancel()
                }
            }
        }
        try Task.checkCancellation()
        let audioFile = try AVAudioFile(forReading: audioURL)
        let totalDuration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
                var cues: [SubtitleCue] = []
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let start = CMTimeGetSeconds(result.range.start)
                    let duration = CMTimeGetSeconds(result.range.duration)
                    cues.append(SubtitleCue(id: cues.count,
                                            start: start,
                                            end: max(start + duration, start + 0.3),
                                            text: text))
                    if totalDuration > 0 {
                        progress(min(1, max(0, CMTimeGetSeconds(result.range.end) / totalDuration)))
                    }
                }
                try Task.checkCancellation()
                return TranscriptionTiming.refine(cues)
            } catch {
                // Wait for the analyzer to stop before letting the caller delete the WAV.
                await analyzer.cancelAndFinishNow()
                if Task.isCancelled { throw AITranscriberError.cancelled }
                throw AITranscriberError.failed(error.localizedDescription)
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    static func resolveLocale(for language: String,
                              using supportedLocale: (Locale) async -> Locale?) async throws -> Locale {
        let requested = try AppleSpeechTranscriber.locale(for: language)
        guard let locale = await supportedLocale(requested) else { throw AITranscriberError.unavailable }
        return locale
    }

    public func cancel() { job.cancel() }
}
