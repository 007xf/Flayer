import Foundation

/// Which voice-activity-detection model a Whisper run uses.
public enum WhisperVADSelection: Equatable, Sendable {
    /// Resolve from the speech model's folder, managed and discovered models, or the app bundle.
    case automatic
    /// No VAD, whatever is in the folder.
    case disabled
    /// This file.
    case file(URL)
}

public struct WhisperRunSummary: Codable, Equatable, Sendable {
    public let vadRequested: Bool
    public let vadRan: Bool
    public let speechSegments: Int?
    public let coarseTimingCues: Int
    public let removedCues: Int
    public let dtwRequested: Bool
    public let dtwRan: Bool
    public internal(set) var vadRetriedWithoutModel = false
}

/// Starting points for the pinned whisper.cpp CLI. Leave beam, best-of and temperature
/// fallback at the engine defaults.
private struct WhisperQualityArguments {
    let speechPadMilliseconds = "200"
    let minimumSpeechMilliseconds = "150"
    let maximumSpeechSeconds = "30"
    let vadThreshold: String
    let silenceMilliseconds: String
    let suppressNonSpeech: Bool
    let clearContext: Bool

    init(_ quality: TranscriptionQuality) {
        switch quality {
        case .fast: (vadThreshold, silenceMilliseconds, suppressNonSpeech, clearContext) = ("0.5", "300", false, false)
        case .balanced: (vadThreshold, silenceMilliseconds, suppressNonSpeech, clearContext) = ("0.4", "400", true, false)
        case .precise: (vadThreshold, silenceMilliseconds, suppressNonSpeech, clearContext) = ("0.35", "400", true, true)
        }
    }
}

/// Optional upstream whisper.cpp CLI backend. It runs the installed build's GPU
/// default (Metal when that build supports it), never downloads a model, and does
/// not report Metal as active until the runtime actually announces that backend.
public final class WhisperCLITranscriber: AITranscriber, @unchecked Sendable {
    public let identifier = "whisper.cpp.cli"
    public var displayName: String { FL("Whisper.cpp（可选 Metal）") }
    public let modelURL: URL
    public let executableURL: URL?
    public let ffmpegURL: URL?
    public let useGPU: Bool
    public let vadSelection: WhisperVADSelection
    public let quality: TranscriptionQuality
    private let initialPrompt: String
    private let vadResolver: WhisperVADResolver?
    private let catalogueEntry: WhisperModelEntry?
    private let scratchDirectory: URL?
    private let ffprobeURL: URL?
    private let lock = NSLock()
    private var currentTask: Task<[SubtitleCue], Error>?
    private var activeJob = UUID()
    private var runtimeBackend = FL("尚未运行")
    private var note: String?
    private var detected: String?
    private var runSummary: WhisperRunSummary?
    private var fullJSONSupported: Bool?
    public convenience init(modelURL: URL, executableURL: URL? = nil, ffmpegURL: URL? = nil, useGPU: Bool = true,
                            vad: WhisperVADSelection = .automatic, quality: TranscriptionQuality = .balanced, initialPrompt: String = "") {
        self.init(modelURL: modelURL, executableURL: executableURL, ffmpegURL: ffmpegURL, useGPU: useGPU,
                  vad: vad, quality: quality, initialPrompt: initialPrompt, vadResolver: nil)
    }

    init(modelURL: URL, executableURL: URL? = nil, ffmpegURL: URL? = nil, useGPU: Bool = true,
         vad: WhisperVADSelection = .automatic, quality: TranscriptionQuality = .balanced, initialPrompt: String = "",
         vadResolver: WhisperVADResolver?, catalogueEntry: WhisperModelEntry? = nil, scratchDirectory: URL? = nil,
         ffprobeURL: URL? = nil) {
        self.modelURL = modelURL
        self.vadSelection = vad
        self.vadResolver = vadResolver
        self.catalogueEntry = catalogueEntry
        self.scratchDirectory = scratchDirectory
        self.ffprobeURL = ffprobeURL
        self.quality = quality
        self.initialPrompt = TranscriptionPrompt.normalized(initialPrompt)
        self.executableURL = executableURL ?? Self.findExecutable("whisper-cli")
        self.ffmpegURL = ffmpegURL ?? Self.findExecutable("ffmpeg")
        self.useGPU = useGPU
    }
    public var isAvailable: Bool {
        guard let executableURL, let ffmpegURL else { return false }
        return FileManager.default.isExecutableFile(atPath: executableURL.path)
            && FileManager.default.isExecutableFile(atPath: ffmpegURL.path)
            && modelURL.isFileURL && FileManager.default.fileExists(atPath: modelURL.path)
    }
    public var lastRuntimeBackend: String {
        lock.lock(); defer { lock.unlock() }; return runtimeBackend
    }
    /// A remark about the last run the person should see (VAD was not used because whisper-cli rejected it); nil when there is none.
    /// Cleared at the start of every run.
    public var lastNote: String? {
        lock.lock(); defer { lock.unlock() }; return note
    }
    /// The language whisper-cli reported for the last run when it was started with "auto" ("en", "zh", ...); nil when it did not say
    /// (a language was given, or the output has no such line). Cleared at the start of every run.
    public var lastDetectedLanguage: String? {
        lock.lock(); defer { lock.unlock() }; return detected
    }
    /// Observations for the completed inference. Cleared when a new run starts.
    public var lastRunSummary: WhisperRunSummary? {
        lock.withLock { runSummary }
    }
    /// The VAD model this transcriber would pass to whisper-cli now, nil when none.
    public var resolvedVADModelURL: URL? {
        switch vadSelection {
        case .disabled: return nil
        case .file:
            let resolver = vadResolver ?? WhisperVADResolver(managedFolder: nil, discoveredFolders: [], bundledFolder: nil)
            return resolver.resolve(for: modelURL, selection: vadSelection)
        case .automatic:
            return (vadResolver ?? .current).resolve(for: modelURL)
        }
    }
    public func transcribe(mediaURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        try await transcribe(inputURL: mediaURL, extractsAudio: true, language: language, progress: SpeechProgress(report: progress))
    }

    public func transcribe(audioURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        guard audioURL.isFileURL else { throw AITranscriberError.noAudioTrack }
        return try await transcribe(inputURL: audioURL, extractsAudio: false, language: language, progress: SpeechProgress(report: progress))
    }

    private func transcribe(inputURL: URL, extractsAudio: Bool, language: String, progress: SpeechProgress) async throws -> [SubtitleCue] {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: modelURL.path) else { throw AITranscriberError.modelNotFound(modelURL.path) }
        guard let executableURL, FileManager.default.isExecutableFile(atPath: executableURL.path),
              !extractsAudio || ffmpegURL.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) == true else {
            throw AITranscriberError.failed(FL("Flayer 的安装已损坏：缺少 whisper-cli 或 FFmpeg。请重新安装 Flayer。"))
        }
        guard language.count <= 32, language.range(of: #"^[A-Za-z]{2,8}(?:[-_][A-Za-z0-9]{1,8})*$"#, options: .regularExpression) != nil else {
            throw AITranscriberError.failed(FL("转写语言无效。"))
        }
        let jobID = UUID()
        let vad = resolvedVADModelURL
        let usage = WhisperModelUsage.shared.begin([modelURL] + (vad.map { [$0] } ?? []))
        defer { WhisperModelUsage.shared.end(usage); finish(job: jobID) }
        let task = install(job: jobID) { [modelURL, useGPU, ffmpegURL, ffprobeURL, quality, initialPrompt, catalogueEntry, scratchDirectory] in
            let folder = (scratchDirectory ?? FileManager.default.temporaryDirectory).appendingPathComponent("Flayer-Whisper-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let audio: URL
            progress(0)
            if extractsAudio {
                let source = MediaSource(url: inputURL, kind: inputURL.isFileURL ? .file : .url)
                audio = folder.appendingPathComponent("01 audio.wav")
                try await AudioExtractor(executableURL: ffmpegURL, probeExecutableURL: ffprobeURL)
                    .extract(from: source, to: audio, quality: quality, progress: { progress($0 * 0.1) })
                progress(0.1)
            } else {
                audio = inputURL
            }
            try Task.checkCancellation()
            let output = folder.appendingPathComponent("02 transcript")
            let normalized = language.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? "auto"
            let subtitle = output.appendingPathExtension("srt")
            let tokenOutput = output.appendingPathExtension("json")
            let executionURL = executableURL
            let fullJSON = try await self.fullJSONCapability()
            let dtwPreset = Self.dtwPreset(for: catalogueEntry, quality: quality, fullJSON: fullJSON)
            func run(vad: URL?) async throws -> BackendProcess.Result {
                try? FileManager.default.removeItem(at: subtitle)
                try? FileManager.default.removeItem(at: tokenOutput)
                let arguments = Self.arguments(modelPath: modelURL.path, audioPath: audio.path, language: normalized, outputBase: output.path,
                                               useGPU: useGPU, vadModelPath: vad?.path, fullJSON: fullJSON,
                                               quality: quality, initialPrompt: initialPrompt, dtwPreset: dtwPreset)
                return try await BackendProcess.run(executable: executionURL, arguments: arguments,
                                                    timeout: 10800, outputLimit: 32 * 1024 * 1024, discardStdout: true, killProcessGroup: true)
            }
            var effectiveVAD = vad != nil
            var result = try await run(vad: vad)
            try Task.checkCancellation()
            if vad != nil, let rejection = Self.vadRejection(status: result.status, standardError: result.stderr, outputExists: FileManager.default.fileExists(atPath: subtitle.path)) {
                // An older whisper-cli does not know the VAD options, or the program cannot use the VAD file: once more without them,
                // and the note says which of the two it was.
                result = try await run(vad: nil)
                effectiveVAD = false
                try Task.checkCancellation()
                self.recordNote(rejection == .optionUnknown ? FL("这台 Mac 上的 whisper-cli 不支持语音检测，这次转写没有使用语音检测。")
                                                            : FL("语音检测模型无法使用，这次转写没有使用语音检测。请在“设置 › 扩展”中删除它，下次转写时会再次询问是否下载。"), job: jobID)
            }
            try Task.checkCancellation()
            guard result.status == 0 else { throw AITranscriberError.failed(FL("Whisper 转写失败，请检查模型与 whisper.cpp 版本。")) }
            let diagnostics = String(decoding: result.stderr, as: UTF8.self).lowercased()
            let detectedLanguage = Self.detectedLanguage(inDiagnostics: diagnostics)
            self.recordDetectedLanguage(detectedLanguage, job: jobID)
            self.recordRuntime(diagnostics.contains("ggml_metal_init") || diagnostics.contains("using metal") ? FL("Metal（运行时确认）") : FL("CPU 或其它后端（未确认 Metal）"), job: jobID)
            guard let size = (try? subtitle.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= SubtitleTranslationService.maximumInputBytes else { throw AITranscriberError.failed(FL("Whisper 没有生成有效字幕文件。")) }
            let document = try SubtitleParser.parse(url: subtitle)
            let vadStatus = Self.vadStatus(lowercased: effectiveVAD ? diagnostics : "")
            let dtwRan = dtwPreset != nil && Self.dtwIsEnabled(in: diagnostics)
            let segments: [TranscriptionTiming.Segment]
            if fullJSON, let data = Self.readTimingOutput(tokenOutput) {
                let mapping = effectiveVAD ? (vadStatus.regions?.isEmpty == false ? diagnostics : "") : nil
                segments = WhisperTimingOutput.segments(document.cues, json: data,
                    vadDiagnostics: mapping, useDTW: dtwRan)
            } else {
                segments = document.cues.map { .init(cue: $0) }
            }
            let refined = TranscriptionTiming.process(segments, quality: quality,
                language: normalized == "auto" ? detectedLanguage ?? normalized : normalized,
                speechRegions: vadStatus.regions)
            try Task.checkCancellation()
            self.recordRunSummary(.init(vadRequested: vad != nil, vadRan: vadStatus.ran, speechSegments: vadStatus.count,
                coarseTimingCues: refined.coarseTimingCues, removedCues: refined.removedCues,
                dtwRequested: dtwPreset != nil, dtwRan: dtwRan, vadRetriedWithoutModel: vad != nil && !effectiveVAD), job: jobID)
            progress(1)
            return refined.cues
        }
        return try await withTaskCancellationHandler {
            let cues = try await task.value
            try Task.checkCancellation()
            return cues
        } onCancel: {
            task.cancel()
        }
    }
    public func cancel() {
        lock.lock(); let task = currentTask; lock.unlock()
        task?.cancel()
    }
    private func install(job: UUID, operation: @escaping @Sendable () async throws -> [SubtitleCue]) -> Task<[SubtitleCue], Error> {
        let (task, previous) = lock.withLock {
            let previous = currentTask
            let task = Task {
                if let previous { previous.cancel(); _ = await previous.result }
                try Task.checkCancellation()
                let cues = try await operation()
                try Task.checkCancellation()
                return cues
            }
            currentTask = task
            activeJob = job
            runtimeBackend = FL("正在运行")
            note = nil
            detected = nil
            runSummary = nil
            return (task, previous)
        }
        previous?.cancel()
        return task
    }
    private func finish(job: UUID) {
        lock.lock(); defer { lock.unlock() }
        if activeJob == job { currentTask = nil }
    }
    private func recordNote(_ value: String, job: UUID) {
        lock.lock(); defer { lock.unlock() }
        if activeJob == job { note = value }
    }
    private func recordDetectedLanguage(_ value: String?, job: UUID) {
        lock.lock(); defer { lock.unlock() }
        if activeJob == job { detected = value }
    }
    private func recordRunSummary(_ value: WhisperRunSummary, job: UUID) {
        lock.withLock { if activeJob == job { runSummary = value } }
    }
    /// The language in whisper-cli's line "auto-detected language: en (p = 0.97)"; nil when there is no such line.
    static func detectedLanguage(inDiagnostics text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: "auto-detected language:", options: .caseInsensitive) else { continue }
            let code = line[range.upperBound...].trimmingCharacters(in: .whitespaces).prefix { $0.isLetter || $0 == "-" }
            if (2...8).contains(code.count) { return code.lowercased() }
        }
        return nil
    }
    private func recordRuntime(_ value: String, job: UUID) {
        lock.lock(); defer { lock.unlock() }
        if activeJob == job { runtimeBackend = value }
    }
    /// Enable for one quality in the lab after validating the pinned runtime and model.
    static let dtwQuality: TranscriptionQuality? = nil

    static func dtwPreset(for entry: WhisperModelEntry?, quality: TranscriptionQuality, fullJSON: Bool,
                          enabledQuality: TranscriptionQuality? = dtwQuality) -> String? {
        guard fullJSON, quality == enabledQuality, let entry, entry.kind == .speech else { return nil }
        return entry.dtwPreset
    }

    static func arguments(modelPath: String, audioPath: String, language: String, outputBase: String, useGPU: Bool,
                          vadModelPath: String?, fullJSON: Bool = false, quality: TranscriptionQuality = .balanced,
                          initialPrompt: String = "", dtwPreset: String? = nil) -> [String] {
        var arguments = ["--model", modelPath, "--file", audioPath, "--language", language, "--output-srt", "--output-file", outputBase]
        let tuning = WhisperQualityArguments(quality)
        // The pinned CLI enables its model-independent token timestamps with this option.
        if fullJSON { arguments.append("--output-json-full") }
        if !useGPU { arguments.append("--no-gpu") }
        if tuning.suppressNonSpeech { arguments.append("--suppress-nst") }
        if tuning.clearContext { arguments += ["--max-context", "0"] }
        if fullJSON, let dtwPreset { arguments += ["--dtw", dtwPreset, "--no-flash-attn"] }
        if let vadModelPath {
            arguments += ["--vad", "--vad-model", vadModelPath, "--vad-speech-pad-ms", tuning.speechPadMilliseconds,
                          "--vad-min-silence-duration-ms", tuning.silenceMilliseconds,
                          "--vad-min-speech-duration-ms", tuning.minimumSpeechMilliseconds,
                          "--vad-threshold", tuning.vadThreshold, "--vad-max-speech-duration-s", tuning.maximumSpeechSeconds]
        }
        // Older helpers may print parsed defaults in a usage message after an unknown flag.
        // Parse all other flags before supplying the prompt.
        if !initialPrompt.isEmpty { arguments += ["--prompt", initialPrompt] }
        return arguments
    }

    /// These diagnostics are emitted by whisper.cpp 1.9.5's VAD pipeline.
    static func vadStatus(in diagnostics: String) -> (ran: Bool, count: Int?, regions: [ClosedRange<Double>]?) {
        vadStatus(lowercased: diagnostics.lowercased())
    }

    private static func vadStatus(lowercased diagnostics: String) -> (ran: Bool, count: Int?, regions: [ClosedRange<Double>]?) {
        let enabled = "whisper_vad: vad is enabled, processing speech segments only"
        let countPrefix = "whisper_vad: detected "
        let countSuffix = " speech segments"
        let lines = diagnostics.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains(enabled) else { return (false, nil, nil) }
        let regions = WhisperTimingOutput.speechRegions(in: diagnostics).map(\.original)
        let detected = lines.lazy.compactMap { line -> Int? in
            guard line.hasPrefix(countPrefix), line.hasSuffix(countSuffix) else { return nil }
            let text = line.dropFirst(countPrefix.count).dropLast(countSuffix.count)
            return Int(text).flatMap { $0 >= 0 ? $0 : nil }
        }.first
        let zeroMarker = "whisper_vad_segments_from_probs: final speech segments after filtering: 0"
        let count = detected ?? (lines.contains(zeroMarker) ? 0 : nil)
        let completeRegions = regions.isEmpty || count.map { $0 != regions.count } == true ? nil : regions
        return (count != nil || !regions.isEmpty, count ?? (regions.isEmpty ? nil : regions.count),
                count == 0 ? [] : completeRegions)
    }

    static func dtwIsEnabled(in diagnostics: String) -> Bool {
        diagnostics.split(whereSeparator: \.isNewline).contains {
            $0.range(of: #"^whisper_init_with_params_no_state: dtw\s*=\s*1\s*$"#, options: .regularExpression) != nil
        }
    }

    /// A capability query may run separately from inference, and is cached for this transcriber.
    func fullJSONCapability() async throws -> Bool {
        guard let executableURL else { return false }
        if let supported = lock.withLock({ fullJSONSupported }) { return supported }
        guard let supported = try await Self.supportsFullJSON(executable: executableURL) else { return false }
        lock.withLock { fullJSONSupported = supported }
        return supported
    }

    private static func supportsFullJSON(executable: URL) async throws -> Bool? {
        if executable == BackendToolLocator.bundledExecutable("whisper-cli") { return true }
        // A locally installed CLI can be older than the bundle. Probe before transcription,
        // so a missing option never requires running the recognition twice.
        let result = try? await BackendProcess.run(executable: executable, arguments: ["--help"],
                                                   timeout: 5, outputLimit: 128 * 1024, killProcessGroup: true)
        try Task.checkCancellation()
        guard let result, result.status == 0 else { return nil }
        return [result.stdout, result.stderr].contains { output in
            String(decoding: output, as: UTF8.self)
                .split { $0.isWhitespace || $0 == "," }.contains("--output-json-full")
        }
    }

    private static func readTimingOutput(_ url: URL) -> Data? {
        let maximumSize = SubtitleTranslationService.maximumInputBytes
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: maximumSize + 1), data.count <= maximumSize else { return nil }
        return data
    }

    /// Why a run that was given the VAD options failed because of them.
    enum VADRejection: Equatable {
        /// The program does not know the options (an older build).
        case optionUnknown
        /// The program knows them but cannot use the VAD file (damaged, or not a VAD model).
        case modelUnusable
    }

    /// Why a run that was given the VAD options failed because of them, nil when it did not: whisper-cli prints "unknown argument" and
    /// usage (and exits 0 in the builds that lack the options), or it fails and names the VAD model, or it ends without an output
    /// file after printing its usage text. A run that fails for another reason is not repeated.
    static func vadRejection(status: Int32, standardError: Data, outputExists: Bool) -> VADRejection? {
        let text = String(decoding: standardError.prefix(64 * 1024), as: UTF8.self).lowercased()
        let lines = text.split(whereSeparator: \.isNewline)
        let optionErrors = ["unknown argument", "unknown option", "unrecognized option", "unrecognised option", "invalid option", "invalid argument"]
        if let unknown = lines.first(where: { line in optionErrors.contains { line.contains($0) } }) {
            return unknown.contains("--vad") || !unknown.contains("--") ? .optionUnknown : nil
        }
        if status != 0 {
            let vadError = lines.contains { $0.contains("vad") && ($0.contains("failed") || $0.contains("error")) }
            return vadError ? .modelUnusable : nil
        }
        return !outputExists && text.contains("usage:") ? .optionUnknown : nil
    }

    static func vadWasRejected(status: Int32, standardError: Data, outputExists: Bool) -> Bool {
        vadRejection(status: status, standardError: standardError, outputExists: outputExists) != nil
    }

    private static func findExecutable(_ name: String) -> URL? {
        BackendToolLocator.executable(name)
    }
}
