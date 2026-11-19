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
    func cancel()
}

public extension AITranscriber {
    func cancel() {}
}

public enum AITranscriberError: LocalizedError {
    case notAuthorized
    case unavailable
    case onDeviceModelUnavailable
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
    /// The official voice-activity-detection model (whisper.cpp's Silero v5.1.2 conversion) that whisper-cli takes with `--vad-model`.
    public static let vadModelName = "ggml-silero-v5.1.2.bin"
    /// The name an earlier Flayer used for the VAD model; a file of this name still counts as the VAD model.
    public static let legacyVADModelName = "silero-vad-16k.bin"
    /// The VAD file names in the order they are looked for.
    public static var vadModelNames: [String] { [vadModelName, legacyVADModelName] }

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
        URL(fileURLWithPath: (defaultModelDirectory as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// The VAD model in `folder`: the official file, else the legacy one, nil when neither exists.
    public static func existingVADModel(in folder: URL, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL? {
        for name in vadModelNames {
            let candidate = folder.appendingPathComponent(name)
            if fileExists(candidate.path) { return candidate }
        }
        return nil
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
            let expanded = (WhisperModelLayout.defaultModelDirectory as NSString).expandingTildeInPath
            let candidate = URL(fileURLWithPath: expanded).appendingPathComponent("ggml-base.bin")
            self.modelURL = FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
    }

    public var isAvailable: Bool {
        guard let modelURL else { return false }
        return WhisperCLITranscriber(modelURL: modelURL).isAvailable
    }

    public func transcribe(mediaURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        guard let modelURL else {
            throw AITranscriberError.modelNotFound(WhisperModelLayout.defaultModelDirectory)
        }
        let transcriber = WhisperCLITranscriber(modelURL: modelURL)
        cliTranscriber?.cancel()
        cliTranscriber = transcriber
        return try await transcriber.transcribe(mediaURL: mediaURL, language: language, progress: progress)
    }
}

extension WhisperTranscriber {
    public func cancel() { cliTranscriber?.cancel() }
}

// MARK: - Apple Speech transcriber

/// Apple Speech framework based transcriber. On macOS 26+ it prefers the modern
/// SpeechAnalyzer/SpeechTranscriber pipeline (on-device, no streaming server),
/// otherwise it uses on-device SFSpeechRecognizer on an exported audio track.
public final class AppleSpeechTranscriber: AITranscriber {
    struct LegacyRecognizer {
        let isAvailable: Bool
        let supportsOnDeviceRecognition: Bool
        let recognitionTask: (SFSpeechURLRecognitionRequest, @escaping (SFSpeechRecognitionResult?, Error?) -> Void) -> SFSpeechRecognitionTask?
    }

    public let identifier = "apple.speech"
    public var displayName: String { "Apple Speech (on-device)" }

    private let makeLegacyRecognizer: (Locale) -> LegacyRecognizer?
    private var legacyTask: SFSpeechRecognitionTask?
    @available(macOS 26.0, *)
    private var modernTranscriber: ModernSpeechTranscriber? {
        get { _modernTranscriber as? ModernSpeechTranscriber }
        set { _modernTranscriber = newValue }
    }
    private var _modernTranscriber: AnyObject?

    public convenience init() {
        self.init { locale in
            guard let recognizer = SFSpeechRecognizer(locale: locale) else { return nil }
            return LegacyRecognizer(isAvailable: recognizer.isAvailable,
                                    supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition) { request, handler in
                recognizer.recognitionTask(with: request, resultHandler: handler)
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
        let authorization = await SpeechAuthorization.request()
        guard authorization == .authorized else { throw AITranscriberError.notAuthorized }
        let legacyRecognizer: LegacyRecognizer?
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            legacyRecognizer = nil
        } else {
            legacyRecognizer = try availableLegacyRecognizer(for: language)
        }
        let audioURL = try await AudioTrackExporter.exportAudio(from: mediaURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        if let legacyRecognizer {
            return try await transcribeLegacy(audioURL: audioURL, recognizer: legacyRecognizer, progress: progress)
        }
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            let modern = ModernSpeechTranscriber()
            _modernTranscriber = modern
            return try await transcribeWithLegacyFallback(audioURL: audioURL, language: language, progress: progress) {
                try await modern.transcribeWithAvailableEngine(audioURL: audioURL, language: language, progress: progress)
            }
        }
        return try await transcribeLegacy(audioURL: audioURL, language: language, progress: progress)
    }

    func transcribeWithLegacyFallback(audioURL: URL,
                                      language: String,
                                      progress: ((Double) -> Void)?,
                                      transcribeModern: () async throws -> [SubtitleCue]) async throws -> [SubtitleCue] {
        let modernError: Error?
        do {
            return try await transcribeModern()
        } catch AITranscriberError.cancelled {
            throw AITranscriberError.cancelled
        } catch AITranscriberError.unavailable {
            // The available modern engine could not resolve the requested locale.
            modernError = nil
        } catch is CancellationError {
            // Swift cancellation used to fall through to legacy recognition.
            modernError = nil
        } catch {
            modernError = error
        }

        let recognizer: LegacyRecognizer
        do {
            recognizer = try availableLegacyRecognizer(for: language)
        } catch {
            throw modernError ?? error
        }
        return try await transcribeLegacy(audioURL: audioURL, recognizer: recognizer, progress: progress)
    }

    public func cancel() {
        legacyTask?.cancel()
        legacyTask = nil
        if #available(macOS 26.0, *) {
            modernTranscriber?.cancel()
            _modernTranscriber = nil
        }
    }

    // MARK: SFSpeechRecognizer fallback

    func transcribeLegacy(audioURL: URL,
                          language: String,
                          progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        let recognizer = try availableLegacyRecognizer(for: language)
        return try await transcribeLegacy(audioURL: audioURL, recognizer: recognizer, progress: progress)
    }

    private func availableLegacyRecognizer(for language: String) throws -> LegacyRecognizer {
        let locale = AppleSpeechTranscriber.locale(for: language)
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
        let duration = AudioTrackExporter.duration(of: audioURL)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[SubtitleCue], Error>) in
            let state = SpeechResumeState()
            legacyTask = recognizer.recognitionTask(request) { result, error in
                if let error {
                    if state.finish() { continuation.resume(throwing: AITranscriberError.failed(error.localizedDescription)) }
                    return
                }
                guard let result else { return }
                if let progress, duration > 0 {
                    let last = result.bestTranscription.segments.last?.timestamp ?? 0
                    progress(min(1, max(0, last / duration)))
                }
                if result.isFinal {
                    if state.finish() { continuation.resume(returning: AppleSpeechTranscriber.cues(from: result.bestTranscription)) }
                }
            }
        }
    }

    // MARK: Helpers

    static func locale(for language: String) -> Locale {
        let trimmed = language.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto" else { return Locale.current }
        if trimmed.contains("-") || trimmed.contains("_") { return Locale(identifier: trimmed.replacingOccurrences(of: "_", with: "-")) }
        return Locale(identifier: trimmed)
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

/// Thread-safe single-resume guard for continuation callbacks.
private final class SpeechResumeState {
    private let lock = NSLock()
    private var finished = false

    func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}

/// Requests Speech recognition authorization on behalf of the transcriber.
private enum SpeechAuthorization {
    static func request() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}

// MARK: - Audio extraction

/// Extracts the audio track of a media file into a temporary m4a suitable for
/// both SFSpeechRecognizer and SpeechAnalyzer.
public enum AudioTrackExporter {
    public enum ExportError: LocalizedError {
        case noAudioTrack
        case exportFailed(String)
        public var errorDescription: String? {
            switch self {
            case .noAudioTrack: return "No audio track to export"
            case .exportFailed(let reason): return "Audio export failed: " + reason
            }
        }
    }

    public static func exportAudio(from mediaURL: URL) async throws -> URL {
        let asset = AVURLAsset(url: mediaURL)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !audioTracks.isEmpty else { throw ExportError.noAudioTrack }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ExportError.exportFailed("cannot create export session")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerTranscription", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent(UUID().uuidString + ".m4a")
        session.outputURL = outputURL
        session.outputFileType = .m4a
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        guard session.status == .completed else {
            throw ExportError.exportFailed(session.error?.localizedDescription ?? "unknown error")
        }
        return outputURL
    }

    public static func duration(of url: URL) -> Double {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { return 0 }
        let duration = CMTimeGetSeconds(track.timeRange.duration)
        return duration.isFinite ? duration : 0
    }
}

// MARK: - macOS 26 SpeechAnalyzer pipeline

/// Modern on-device speech pipeline (macOS 26+). Uses the time-indexed
/// SpeechTranscriber results to build phrase-level cues.
@available(macOS 26.0, *)
public final class ModernSpeechTranscriber {
    private var analyzer: SpeechAnalyzer?
    private var cancelled = false

    public init() {}

    public func transcribe(audioURL: URL,
                           language: String,
                           progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        guard SpeechTranscriber.isAvailable else { throw AITranscriberError.unavailable }
        return try await transcribeWithAvailableEngine(audioURL: audioURL, language: language, progress: progress)
    }

    fileprivate func transcribeWithAvailableEngine(audioURL: URL,
                                                   language: String,
                                                   progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        let locale = try await Self.resolveLocale(for: language) { requested in
            await SpeechTranscriber.supportedLocale(equivalentTo: requested)
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        // Install the on-device model if necessary (first run).
        let installed = await SpeechTranscriber.installedLocales
        if installed.contains(where: { $0.identifier == locale.identifier }) == false {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        let audioFile = try AVAudioFile(forReading: audioURL)
        let totalDuration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        let analyzer = try await SpeechAnalyzer(inputAudioFile: audioFile,
                                               modules: [transcriber],
                                               finishAfterFile: true)
        self.analyzer = analyzer
        var cues: [SubtitleCue] = []
        do {
            for try await result in transcriber.results {
                if cancelled { throw AITranscriberError.cancelled }
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let start = CMTimeGetSeconds(result.range.start)
                let duration = CMTimeGetSeconds(result.range.duration)
                cues.append(SubtitleCue(id: cues.count,
                                        start: start,
                                        end: max(start + duration, start + 0.3),
                                        text: text))
                if let progress, totalDuration > 0 {
                    progress(min(1, max(0, CMTimeGetSeconds(result.range.end) / totalDuration)))
                }
            }
        } catch {
            if cancelled { throw AITranscriberError.cancelled }
            throw AITranscriberError.failed(error.localizedDescription)
        }
        self.analyzer = nil
        return cues
    }

    static func resolveLocale(for language: String,
                              using supportedLocale: (Locale) async -> Locale?) async throws -> Locale {
        let requested = AppleSpeechTranscriber.locale(for: language)
        guard let locale = await supportedLocale(requested) else { throw AITranscriberError.unavailable }
        return locale
    }

    public func cancel() {
        cancelled = true
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
        analyzer = nil
    }
}
