import Foundation

/// Which voice-activity-detection model a Whisper run uses.
public enum WhisperVADSelection: Equatable, Sendable {
    /// The VAD model next to the speech model (the official file, else the legacy one), when there is one.
    case automatic
    /// No VAD, whatever is in the folder.
    case disabled
    /// This file.
    case file(URL)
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
    private let lock = NSLock()
    private var currentTask: Task<[SubtitleCue], Error>?
    private var activeJob = UUID()
    private var runtimeBackend = FL("尚未运行")
    private var note: String?
    private var detected: String?
    public init(modelURL: URL, executableURL: URL? = nil, ffmpegURL: URL? = nil, useGPU: Bool = true, vad: WhisperVADSelection = .automatic) {
        self.modelURL = modelURL
        self.vadSelection = vad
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
    /// The VAD model this transcriber would pass to whisper-cli now, nil when none.
    public var resolvedVADModelURL: URL? {
        switch vadSelection {
        case .disabled: return nil
        case .file(let url): return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .automatic: return WhisperModelLayout.existingVADModel(in: modelURL.deletingLastPathComponent())
        }
    }
    public func transcribe(mediaURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        guard mediaURL.isFileURL else { throw AITranscriberError.failed(FL("Whisper 转写需要本地媒体文件；请先保存可授权的媒体。")) }
        guard FileManager.default.fileExists(atPath: modelURL.path) else { throw AITranscriberError.modelNotFound(modelURL.path) }
        guard let executableURL, let ffmpegURL, isAvailable else { throw AITranscriberError.failed(FL("Flayer 的安装已损坏：缺少 whisper-cli 或 FFmpeg。请重新安装 Flayer。")) }
        guard language.count <= 32, language.range(of: #"^[A-Za-z]{2,8}(?:[-_][A-Za-z0-9]{1,8})*$"#, options: .regularExpression) != nil else {
            throw AITranscriberError.failed(FL("转写语言无效。"))
        }
        let jobID = UUID()
        let vad = resolvedVADModelURL
        let task = Task { [modelURL, useGPU] () async throws -> [SubtitleCue] in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-Whisper-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let audio = folder.appendingPathComponent("01 audio.wav")
            progress?(0)
            let extracted = try await BackendProcess.run(executable: ffmpegURL, arguments: ["-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-i", mediaURL.path, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", audio.path], timeout: 300)
            guard extracted.status == 0 else { throw AITranscriberError.noAudioTrack }
            try Task.checkCancellation()
            progress?(0.1)
            let output = folder.appendingPathComponent("02 transcript")
            let normalized = language.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? "auto"
            let subtitle = output.appendingPathExtension("srt")
            let executionURL = executableURL
            func run(vad: URL?) async throws -> BackendProcess.Result {
                try? FileManager.default.removeItem(at: subtitle)
                let arguments = Self.arguments(modelPath: modelURL.path, audioPath: audio.path, language: normalized, outputBase: output.path,
                                               useGPU: useGPU, vadModelPath: vad?.path)
                return try await BackendProcess.run(executable: executionURL, arguments: arguments,
                                                    timeout: 10800, outputLimit: 16 * 1024 * 1024, discardStdout: true)
            }
            var result = try await run(vad: vad)
            try Task.checkCancellation()
            if vad != nil, let rejection = Self.vadRejection(status: result.status, standardError: result.stderr, outputExists: FileManager.default.fileExists(atPath: subtitle.path)) {
                // An older whisper-cli does not know the VAD options, or the program cannot use the VAD file: once more without them,
                // and the note says which of the two it was.
                result = try await run(vad: nil)
                try Task.checkCancellation()
                self.recordNote(rejection == .optionUnknown ? FL("这台 Mac 上的 whisper-cli 不支持语音检测，这次转写没有使用语音检测。")
                                                            : FL("语音检测模型无法使用，这次转写没有使用语音检测。请在设置 › 扩展中删除它，下次转写时会再次询问是否下载。"), job: jobID)
            }
            try Task.checkCancellation()
            guard result.status == 0 else { throw AITranscriberError.failed(FL("Whisper 转写失败，请检查模型与 whisper.cpp 版本。")) }
            let diagnostics = String(decoding: result.stderr, as: UTF8.self).lowercased()
            self.recordDetectedLanguage(Self.detectedLanguage(inDiagnostics: diagnostics), job: jobID)
            self.recordRuntime(diagnostics.contains("ggml_metal_init") || diagnostics.contains("using metal") ? FL("Metal（运行时确认）") : FL("CPU 或其它后端（未确认 Metal）"), job: jobID)
            guard let size = (try? subtitle.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= SubtitleTranslationService.maximumInputBytes else { throw AITranscriberError.failed(FL("Whisper 没有生成有效字幕文件。")) }
            let document = try SubtitleParser.parse(url: subtitle)
            guard !document.cues.isEmpty else { throw AITranscriberError.failed(FL("未检测到可转写的语音。")) }
            progress?(1)
            return document.cues
        }
        install(task, job: jobID)
        let usage = WhisperModelUsage.shared.begin([modelURL] + (vad.map { [$0] } ?? []))
        defer { WhisperModelUsage.shared.end(usage); finish(job: jobID) }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    public func cancel() {
        lock.lock(); let task = currentTask; lock.unlock()
        task?.cancel()
    }
    private func install(_ task: Task<[SubtitleCue], Error>, job: UUID) {
        lock.lock(); let previous = currentTask; currentTask = task; activeJob = job; runtimeBackend = FL("正在运行"); note = nil; detected = nil; lock.unlock()
        previous?.cancel()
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
    /// The whisper-cli argument vector for one run. With a VAD model, `--vad --vad-model <path>` follow the usual options.
    static func arguments(modelPath: String, audioPath: String, language: String, outputBase: String, useGPU: Bool, vadModelPath: String?) -> [String] {
        var arguments = ["--model", modelPath, "--file", audioPath, "--language", language, "--output-srt", "--output-file", outputBase]
        if !useGPU { arguments.append("--no-gpu") }
        if let vadModelPath { arguments += ["--vad", "--vad-model", vadModelPath] }
        return arguments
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
        let unknownOption = ["unknown argument", "unknown option", "unrecognized option", "unrecognised option", "invalid option", "invalid argument"]
            .contains { text.contains($0) }
        if unknownOption { return .optionUnknown }
        if status != 0 { return text.contains("vad") ? .modelUnusable : nil }
        return !outputExists && text.contains("usage:") ? .optionUnknown : nil
    }

    static func vadWasRejected(status: Int32, standardError: Data, outputExists: Bool) -> Bool {
        vadRejection(status: status, standardError: standardError, outputExists: outputExists) != nil
    }

    private static func findExecutable(_ name: String) -> URL? {
        BackendToolLocator.executable(name)
    }
}
