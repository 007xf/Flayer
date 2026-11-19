import AppKit
import SwiftUI

/// Small utility windows opened from menus, the inspector and settings › 扩展.
@MainActor
enum FlayerUtilityWindows {
    private static var windows: [String: NSWindow] = [:]
    static var visibleTestIdentifiers: [String] { windows.filter { $0.value.isVisible }.keys.sorted() }

    /// The style of a utility window: a transparent title bar over the content (the panel draws its own title).
    static let windowStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .fullSizeContentView]

    /// The band the title bar takes over the top of the content of a utility window (D9). The content runs under it
    /// (`fullSizeContentView`) but is laid out below it, as the safe area of the real window's hosting view; a hosting view that is
    /// not in a window has no such area, so a measurement of it alone is short by exactly this much.
    static var titleBarHeight: CGFloat {
        let content = NSRect(x: 0, y: 0, width: 100, height: 100)
        return max(NSWindow.frameRect(forContentRect: content, styleMask: [.titled, .closable, .resizable]).height - content.height, 0)
    }

    /// The height a panel needs to show all its content at `width` (nil when it cannot be measured): the content in a hosting view of that
    /// width, whose fitting height is the form's whole height, notice included, plus the title bar band the window puts over it.
    /// (The first version measured the hosting view alone and left the panel's status box and Cancel button below the window edge in
    /// the languages that need the room: the title bar's 28 points were missing.)
    static func fittingHeight<Content: View>(of content: Content, width: CGFloat) -> CGFloat? {
        let hosting = NSHostingView(rootView: content.flayerTextScaleRoot().flayerHostedRoot().frame(width: width))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        hosting.layoutSubtreeIfNeeded()
        let height = hosting.fittingSize.height
        return height.isFinite && height > 0 ? ceil(height + titleBarHeight) : nil
    }

    /// The size a panel opens at (P11): the size it was designed at, taller when the language in use needs more room for its content
    /// (longer labels, notes and notices wrap onto more lines), never taller than `screenHeight`. The window's minimum is not touched.
    static func openingSize(designed size: NSSize, contentHeight: CGFloat?, screenHeight: CGFloat) -> NSSize {
        guard let contentHeight else { return size }
        return NSSize(width: size.width, height: min(max(size.height, contentHeight), max(size.height, screenHeight)))
    }

    /// The open window of a panel, nil when it is not open.
    static func window(id: String) -> NSWindow? { windows[id] }

    /// The height a window has after content appeared in it (the step list, a status): never smaller than it is, as tall as the content
    /// needs, never taller than 92 % of the screen's visible height (a window the person made taller than that stays as it is).
    static func grownHeight(current: CGFloat, needed: CGFloat?, visibleHeight: CGFloat) -> CGFloat {
        guard let needed, needed.isFinite else { return current }
        return max(current, min(needed, visibleHeight * 0.92))
    }

    /// Grows the open window of `id` to show `content` whole when it needs more room than the window has. The top edge stays; the
    /// window never shrinks and stays inside the screen's visible area. Nothing happens when the window is not open or already tall enough.
    static func growToFit<Content: View>(id: String, content: () -> Content) {
        guard let window = windows[id], window.isVisible else { return }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        let width = window.contentView?.bounds.width ?? window.frame.width
        let target = grownHeight(current: window.frame.height,
                                 needed: fittingHeight(of: content().tint(FlayerPalette.accent), width: width),
                                 visibleHeight: visible?.height ?? 900)
        guard target > window.frame.height + 0.5 else { return }
        var frame = window.frame
        frame.origin.y -= target - frame.height
        frame.size.height = target
        if let visible, frame.minY < visible.minY { frame.origin.y = visible.minY }
        window.setFrame(frame, display: true, animate: false)
    }

    static func present<Content: View>(id: String, title: String, size: NSSize, minSize: NSSize? = nil, parent: NSWindow?, @ViewBuilder content: () -> Content) {
        if let window = windows[id] { window.makeKeyAndOrderFront(nil); return }
        let screenHeight = ((parent?.screen ?? NSScreen.main)?.visibleFrame.height ?? 900) * 0.92
        let designed = size
        let size = openingSize(designed: designed, contentHeight: fittingHeight(of: content().tint(FlayerPalette.accent), width: designed.width),
                               screenHeight: screenHeight)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: windowStyle,
                              backing: .buffered, defer: false)
        window.title = title
        window.titleVisibility = .hidden  // the panel draws its own title
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = minSize ?? NSSize(width: designed.width * 0.8, height: designed.height * 0.7)
        window.contentView = NSHostingView(rootView: content().tint(FlayerPalette.accent).flayerTextScaleRoot().flayerHostedRoot())
        if let parent {
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
        } else {
            window.center()
        }
        windows[id] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { windows[id] = nil }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor private func currentLocalMedia(_ session: FlayerSession) -> URL? {
    guard let url = session.model.media?.sourceURL, url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
    return url
}

private func cacheFolder(_ name: String) -> URL {
    if let root = FlayerUITestEnvironment.rootURL {
        let folder = root.appendingPathComponent("05 面板缓存/" + name, isDirectory: true)  // l10n-ignore
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!.appendingPathComponent("Flayer/\(name)", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func safeFileName(_ text: String) -> String {
    let cleaned = text.replacingOccurrences(of: "[/:\\\\\\u{0}]", with: "_", options: .regularExpression)
    return String(cleaned.prefix(120))
}

// MARK: - Field rows of the utility panels

/// A labelled field in a grouped form of a utility panel. It is `UtilityFieldRow` with one change (G1): the label column is as wide as the
/// widest label of the panel's rows in the language in use (`column`, never narrower than today's), so a label does not wrap beside its
/// field and the fields of one panel start at one edge.
struct PanelFieldRow: View {
    let label: String
    let column: CGFloat
    let placeholder: String
    @Binding var text: String
    var isSecure = false
    var fieldWidth: CGFloat? = nil
    var trailing: AnyView? = nil

    /// The widest label up to a third of a 560 pt panel, at least today's column.
    static func column(for labels: [String], textScale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.body, scale: textScale)
        let widest = labels.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        return max(FlayerMetrics.utilityLabelColumn, min(ceil(widest) + 2, 190))
    }

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(label).fixedSize(horizontal: false, vertical: true)
                .frame(width: column, alignment: .leading)
            FlayerField(placeholder: placeholder, text: $text, isSecure: isSecure, minHeight: FlayerMetrics.compactFieldHeight)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(width: fieldWidth)
                .frame(maxWidth: fieldWidth == nil ? .infinity : nil)
            if fieldWidth != nil { Spacer(minLength: 0) }
            if let trailing { trailing }
        }
    }
}

// MARK: - Online subtitles (OpenSubtitles)

@MainActor
private final class OnlineSubtitleState: ObservableObject {
    @Published var apiKey = ""
    @Published var hasKey = false
    @Published var languages = "zh-cn,zh-tw,en"
    @Published var searching = false
    @Published var hits: [OnlineSubtitleHit] = []
    @Published var message: String?
    @Published var downloading: String?
    private let store = TranslationCredentialStore(service: "org.flayer.subtitles")
    private let account = OpenSubtitlesRESTConfiguration().apiKeyAccount

    init(snapshot: FlayerOnlineSubtitleSnapshot? = nil) {
        guard let snapshot else { return }
        hasKey = snapshot.hasKey; hits = snapshot.hits; message = snapshot.message
        searching = snapshot.searching; downloading = snapshot.downloading
    }

    func refreshKey() {
        guard !FlayerUITestEnvironment.requested else { hasKey = false; message = FL("GUI 验收使用隔离数据，尚未配置真实服务凭据"); return }
        hasKey = ((try? store.token(for: account)) ?? nil)?.isEmpty == false
    }

    func client() throws -> OpenSubtitlesRESTClient {
        guard !FlayerUITestEnvironment.requested else { throw FlayerError(category: .permissionDenied, message: FL("GUI 隔离验收不读取或写入真实服务凭据")) }
        return try OpenSubtitlesRESTClient()
    }

    func saveKey(_ key: String?) {
        do {
            try client().saveAPIKey(key)
            apiKey = ""
            refreshKey()
            message = key == nil ? FL("已移除 API Key") : FL("API Key 已保存到钥匙串")
        } catch { message = FL("保存失败：\(error.localizedDescription)") }
    }

    func search(_ session: FlayerSession) {
        guard let media = currentLocalMedia(session) else { message = FL("请先播放一个本地视频文件"); return }
        searching = true; message = nil; hits = []
        let codes = languages.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        Task { @MainActor in
            defer { searching = false }
            do {
                hits = try await client().search(mediaURL: media, languages: codes)
                if hits.isEmpty { message = FL("没有找到匹配的字幕") }
            } catch {
                message = FL("搜索失败：\(error.localizedDescription)")
            }
        }
    }

    func download(_ hit: OnlineSubtitleHit, session: FlayerSession) {
        downloading = hit.id
        Task { @MainActor in
            defer { downloading = nil }
            do {
                let data = try await client().download(hit)
                let base = (currentLocalMedia(session)?.deletingPathExtension().lastPathComponent ?? "subtitle") + "." + hit.language
                let ext = hit.format.isEmpty ? "srt" : hit.format.lowercased()
                let url = cacheFolder("OnlineSubtitles").appendingPathComponent(safeFileName(base) + "." + ext)
                try data.write(to: url, options: .atomic)
                try await session.controller.addExternalTrack(url, kind: .subtitle)
                session.ui.showOSD(FL("已加载字幕：\(hit.language)"), symbol: "captions.bubble")
                message = FL("已加载 \(hit.fileName)")
            } catch is CancellationError {
                // Another video opened (or the player closed) before the subtitle could be added.
            } catch let error as FlayerError where error.category == .cancelled {
            } catch {
                message = FL("下载失败：\(error.localizedDescription)")
            }
        }
    }
}

/// What a snapshot puts into the online subtitle panel instead of reading the keychain (nothing else reads it).
struct FlayerOnlineSubtitleSnapshot {
    var hasKey = false
    var hits: [OnlineSubtitleHit] = []
    var message: String?
    var searching = false
    var downloading: String?
}

struct FlayerOnlineSubtitlePanel: View {
    let session: FlayerSession
    @StateObject private var state: OnlineSubtitleState
    private let isSnapshot: Bool
    @Environment(\.flayerTextScale) private var textScale

    init(session: FlayerSession, snapshot: FlayerOnlineSubtitleSnapshot? = nil) {
        self.session = session
        _state = StateObject(wrappedValue: OnlineSubtitleState(snapshot: snapshot))
        isSnapshot = snapshot != nil
    }

    static func show(session: FlayerSession) {
        FlayerUtilityWindows.present(id: "online-subtitles", title: FL("在线字幕"), size: FlayerMetrics.utilityOnlineSubtitlesSize.nsSize, minSize: FlayerMetrics.utilityOnlineSubtitlesMinimum.nsSize, parent: session.window) {
            FlayerOnlineSubtitlePanel(session: session)
        }
    }

    var body: some View {
        let column = PanelFieldRow.column(for: ["API Key", FL("语言代码")], textScale: textScale)
        UtilityPanelPage(title: FL("在线字幕"), status: state.message) {
            Section(FL("OpenSubtitles 账号")) {
                if state.hasKey {
                    LabeledContent("API Key") {
                        HStack(spacing: FlayerSpace.md) {
                            Label(FL("已保存"), systemImage: "checkmark.circle.fill").foregroundStyle(FlayerPalette.success)
                            SettingsButton(FL("移除")) { state.saveKey(nil) }
                        }
                    }
                } else {
                    PanelFieldRow(label: "API Key", column: column, placeholder: FL("在 opensubtitles.com 免费申请后粘贴"), text: $state.apiKey, isSecure: true,
                                    trailing: AnyView(SettingsButton(FL("保存")) { state.saveKey(state.apiKey) }.disabled(state.apiKey.isEmpty)))
                }
            }
            Section(FL("搜索")) {
                LabeledContent(FL("当前文件"), value: currentLocalMedia(session)?.lastPathComponent ?? FL("未播放本地文件"))
                PanelFieldRow(label: FL("语言代码"), column: column, placeholder: FL("zh-cn,en（逗号分隔）"), text: $state.languages)
                HStack {
                    Spacer()
                    SettingsButton(state.searching ? FL("正在搜索…") : FL("按文件指纹搜索"), prominent: true, isDefault: true) { state.search(session) }
                        .disabled(!state.hasKey || state.searching)
                }
            }
            if !state.hits.isEmpty {
                Section(FL("结果（\(state.hits.count)）")) {
                    ForEach(state.hits) { hit in
                        HStack {
                            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                                Text(hit.release.isEmpty ? hit.fileName : hit.release).lineLimit(1)
                                Text(FL("\(hit.language) · \(hit.format.uppercased()) · 下载 \(hit.downloads) · 评分 \(FlayerL10n.decimal("%.1f", hit.rating))"))
                                    .settingsCaption()
                            }
                            Spacer()
                            SettingsButton(state.downloading == hit.id ? FL("下载中…") : FL("下载并加载")) { state.download(hit, session: session) }
                                .disabled(state.downloading != nil)
                        }
                    }
                }
            }
        }
        .onAppear { if !isSnapshot { state.refreshKey() } }
    }
}

// MARK: - AI transcription (Whisper / Apple Speech)

/// Boxes a speech engine for a `@Sendable` closure: the engine is used by one run at a time.
private struct SpeechEngineBox: @unchecked Sendable { let engine: AITranscriber }

@MainActor
final class TranscriptionState: ObservableObject {
    enum Engine: String, CaseIterable { case whisper, apple }
    /// The remembered choices of the translation after the transcription (the switch, the language, the output).
    enum Remembered {
        static let translates = "flayer.transcribe.translate"
        static let target = "flayer.transcribe.target"
        static let mode = "flayer.transcribe.translateMode"
    }
    @Published var engine: Engine = .whisper
    @Published var models: [URL] = []
    @Published var model: URL?
    @Published var language = "auto"
    @Published var message: String? { didSet { if message != nil, oldValue == nil { needsRoom?() } } }
    @Published var translates = false { didSet { if remembers { defaults.set(translates, forKey: Remembered.translates) } } }
    @Published var targetLanguage = "zh-Hans" { didSet { if remembers { defaults.set(targetLanguage, forKey: Remembered.target) } } }
    @Published var mode: FlayerTranslationMode = .bilingual { didSet { if remembers { defaults.set(mode.rawValue, forKey: Remembered.mode) } } }
    /// The steps of the run that is going or ended, as the pipeline reports them.
    @Published private(set) var run: TranscriptionPipelineState?
    @Published private(set) var isProvisioning = false
    /// The window asks for more room when something appears in it after it opened (the step list, a status).
    var needsRoom: (() -> Void)?
    private var pipeline: TranscriptionPipeline?
    private var provisioning: Task<Void, Never>?
    private let defaults: UserDefaults
    private var remembers = false

    /// `defaults` holds the remembered choices (a suite in tests).
    init(snapshot: FlayerTranscriptionSnapshot? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let snapshot else {
            translates = defaults.bool(forKey: Remembered.translates)
            targetLanguage = defaults.string(forKey: Remembered.target) ?? defaults.string(forKey: "flayer.translate.target") ?? "zh-Hans"
            mode = defaults.string(forKey: Remembered.mode).flatMap(FlayerTranslationMode.init(rawValue:)) ?? FlayerPreferencesStore.shared.value.translationMode
            remembers = true
            return
        }
        engine = snapshot.usesAppleSpeech ? .apple : .whisper; models = snapshot.models; model = snapshot.model
        message = snapshot.message; run = snapshot.run
        translates = snapshot.translates; targetLanguage = snapshot.targetLanguage; mode = snapshot.mode
        snapshotProgress = snapshot.progress
        snapshotRunning = snapshot.run.map { $0.translates && $0.outcome == nil } ?? false
    }

    /// Snapshots only: a running job that has no task behind it.
    private var snapshotProgress: Double?
    private var snapshotRunning = false

    var modelFolder: URL { URL(fileURLWithPath: (WhisperModelLayout.defaultModelDirectory as NSString).expandingTildeInPath, isDirectory: true) }

    func refreshModels() {
        let files = (try? FileManager.default.contentsOfDirectory(at: modelFolder, includingPropertiesForKeys: nil)) ?? []
        models = files.filter { WhisperModelLayout.isSpeechModelFile($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if model == nil || !(models.contains(model!) || FileManager.default.fileExists(atPath: model!.path)) { model = models.first }
    }

    var isRunning: Bool { pipeline?.isRunning == true || isProvisioning || snapshotProgress != nil || snapshotRunning }

    /// The progress of the whole run (audio, then speech) for the plain progress bar of a run without translation.
    var progress: Double? {
        if let snapshotProgress { return snapshotProgress }
        guard pipeline?.isRunning == true, let run else { return nil }
        return Self.overall(run)
    }

    static func overall(_ state: TranscriptionPipelineState) -> Double? {
        if case .running(let value?) = state.steps[.extractAudio] ?? .waiting { return value * TranscriptionPipelineState.extractionShare }
        if case .running(let value?) = state.steps[.transcribe] ?? .waiting {
            return state.steps[.extractAudio] != nil ? TranscriptionPipelineState.extractionShare + value * (1 - TranscriptionPipelineState.extractionShare) : value
        }
        return 0
    }

    var canRetryTranslation: Bool { !isRunning && run?.translates == true && run?.transcriptFile != nil && run?.failedStep == .translate }

    // MARK: Start

    func start(_ session: FlayerSession, translation: FlayerTranslationEngine, window: NSWindow?) {
        guard !isRunning else { return }
        guard let media = currentLocalMedia(session) else { message = FL("请先播放一个本地媒体文件"); return }
        switch engine {
        case .whisper:
            guard let model else { message = FL("请先选择 Whisper 模型"); return }
            // Asks before anything is downloaded; a missing model or VAD file shows the consent dialog, and the run starts after a
            // successful download. Cancelling it leaves the panel as it was.
            switch WhisperProvisioning.decideOnDisk(chosen: model) {
            case .ready(let ready, let vad):
                begin(session, media: media, whisperModel: ready, vad: vad, translation: translation)
            case .download(let requirement):
                isProvisioning = true; message = nil
                provisioning = Task { @MainActor [weak self] in
                    let outcome = await WhisperModelDownloadDialog.present(requirement, window: window)
                    guard let self else { return }
                    self.isProvisioning = false; self.provisioning = nil
                    // Cancelled while the dialog was up (the window closed): a download that finished anyway does not start a run.
                    if Task.isCancelled, case .ready = outcome { self.refreshModels(); return }
                    switch outcome {
                    case .ready(let ready, let vad):
                        self.refreshModels(); self.model = ready
                        self.begin(session, media: media, whisperModel: ready, vad: vad, translation: translation)
                    case .cancelled: break
                    case .failed(let error): self.message = error.errorDescription
                    }
                }
            }
        case .apple:
            begin(session, media: media, whisperModel: nil, vad: nil, translation: translation)
        }
    }

    private func begin(_ session: FlayerSession, media: URL, whisperModel: URL?, vad: URL?, translation: FlayerTranslationEngine) {
        let speech: AITranscriber
        if let whisperModel {
            speech = WhisperCLITranscriber(modelURL: whisperModel, vad: vad.map { .file($0) } ?? .automatic)
        } else {
            speech = AppleSpeechTranscriber()
        }
        guard speech.isAvailable else {
            if whisperModel != nil {
                // The program ships inside the application: when it cannot be found the installation is damaged.
                let toolsThere = BackendToolLocator.executable("whisper-cli") != nil && BackendToolLocator.executable("ffmpeg") != nil
                message = toolsThere ? FL("请先选择 Whisper 模型") : FL("Flayer 的安装已损坏：缺少 whisper-cli 或 FFmpeg。请重新安装 Flayer。")
            } else {
                message = FL("语音识别不可用，请在系统设置 › 隐私与安全性中允许 Flayer 使用语音识别")
            }
            return
        }
        let language = engine == .apple && language == "auto" ? Locale.current.identifier : language
        let options = TranscriptionPipelineOptions(translates: translates, targetLanguage: targetLanguage, mode: mode, engine: translation,
                                                   spokenLanguage: language, separatesAudioExtraction: whisperModel != nil)
        configureTranslation(session, engine: translation)
        let pipeline = TranscriptionPipeline(options: options)
        pipeline.onChange = { [weak self, weak pipeline] in
            guard let self, let pipeline else { return }
            let hadRun = self.run != nil
            self.run = pipeline.state; self.message = pipeline.message
            if !hadRun || pipeline.state.isFinished { self.needsRoom?() }
        }
        self.pipeline = pipeline
        message = nil; run = nil
        pipeline.start(options: options, dependencies: dependencies(session, speech: speech, media: media, language: language))
        needsRoom?()
    }

    /// 重试翻译: the translation step alone, on the transcript that was written.
    func retryTranslation(_ session: FlayerSession, translation: FlayerTranslationEngine) {
        guard let pipeline, pipeline.canRetryTranslation else { return }
        let options = TranscriptionPipelineOptions(translates: true, targetLanguage: targetLanguage, mode: mode, engine: translation,
                                                   spokenLanguage: language == "auto" && engine == .apple ? Locale.current.identifier : language,
                                                   separatesAudioExtraction: pipeline.state.steps[.extractAudio] != nil)
        configureTranslation(session, engine: translation)
        pipeline.startTranslationOnly(options: options, dependencies: dependencies(session, speech: nil, media: nil, language: language))
    }

    private func dependencies(_ session: FlayerSession, speech: AITranscriber?, media: URL?, language: String) -> TranscriptionPipelineDependencies {
        let box = speech.map(SpeechEngineBox.init)
        let cache = FlayerTranscriptCache.shared
        let generation = cache.generation
        return TranscriptionPipelineDependencies(
            transcribe: { progress in
                guard let box, let media else { throw CancellationError() }
                let cues = try await box.engine.transcribe(mediaURL: media, language: language, progress: progress)
                let cli = box.engine as? WhisperCLITranscriber
                return TranscriptionOutput(cues: cues, detectedLanguage: cli?.lastDetectedLanguage, note: cli?.lastNote)
            },
            cancelTranscription: { box?.engine.cancel() },
            writeTranscript: { cues in
                guard let media else { throw CancellationError() }
                let name = safeFileName(media.deletingPathExtension().lastPathComponent + ".ai." + language) + ".srt"
                return try cache.write(Self.srt(cues), name: name, generation: generation)
            },
            loadTranscript: { url, lines in
                try await session.controller.addExternalTrack(url, kind: .subtitle)
                session.ui.showOSD(FL("AI 字幕已生成并加载（\(lines) 句）"), symbol: "waveform.badge.mic")
            },
            translate: { request, progress in
                try await TranscriptionPipelineTranslation.run(request, progress: progress, using: session.controller.translationService)
            })
    }

    /// The same preparation the translate sheet does before it starts a job with DeepLX (the address of 设置 › 字幕翻译).
    private func configureTranslation(_ session: FlayerSession, engine: FlayerTranslationEngine) {
        guard translates, engine == .deepLX else { return }
        let service = session.controller.translationService
        let address = UserDefaults.standard.string(forKey: "flayer.translate.deeplxEndpoint") ?? ""
        let endpoint = DeepLXConfiguration.validatedEndpoint(address)
        service.configuration.deepLXEndpoint = endpoint
        service.configuration.deepLXTokenAccount = endpoint.flatMap { DeepLXConfiguration.tokenAccount(for: $0) }
    }

    func cancel() {
        if let pipeline, pipeline.isRunning { pipeline.cancel(); return }
        // Before the files came (the consent dialog is open): nothing to stop here; the dialog has its own cancel.
        provisioning?.cancel()
    }

    static func srt(_ cues: [SubtitleCue]) -> String {
        func stamp(_ t: Double) -> String {
            let ms = Int((max(t, 0) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return cues.sorted { $0.start < $1.start }.enumerated().map { index, cue in
            "\(index + 1)\n\(stamp(cue.start)) --> \(stamp(cue.end))\n\(cue.text.trimmingCharacters(in: .whitespacesAndNewlines))\n"
        }.joined(separator: "\n")
    }
}

/// What a snapshot puts into the transcription panel (model files, a running job, a message) instead of reading the disk.
struct FlayerTranscriptionSnapshot {
    var usesAppleSpeech = false
    var models: [URL] = []
    var model: URL?
    var progress: Double?
    var message: String?
    /// The translation after the transcription: the switch, its choices and the engine row's text.
    var translates = false
    var targetLanguage = "zh-Hans"
    var mode: FlayerTranslationMode = .bilingual
    var engine: FlayerTranslationEngine = .openAICompatible
    /// The step list of a run that is going or ended.
    var run: TranscriptionPipelineState?
}

struct FlayerTranscriptionPanel: View {
    let session: FlayerSession
    @ObservedObject private var state: TranscriptionState
    @AppStorage("flayer.translate.engine") private var storedEngine = "apple"
    private let snapshot: FlayerTranscriptionSnapshot?
    private var isSnapshot: Bool { snapshot != nil }
    private let languages: [(String, String)] = [("auto", FL("自动检测")), ("zh", FL("中文")), ("en", FL("英语")), ("ja", FL("日语")), ("ko", FL("韩语")),
                                                 ("fr", FL("法语")), ("de", FL("德语")), ("es", FL("西班牙语")), ("ru", FL("俄语"))]

    init(session: FlayerSession, snapshot: FlayerTranscriptionSnapshot? = nil) {
        self.session = session
        self.snapshot = snapshot
        _state = ObservedObject(wrappedValue: TranscriptionState(snapshot: snapshot))
    }

    fileprivate init(session: FlayerSession, state: TranscriptionState) {
        self.session = session
        self.snapshot = nil
        _state = ObservedObject(wrappedValue: state)
    }

    static func show(session: FlayerSession) {
        let state = TranscriptionState()
        FlayerUtilityWindows.present(id: "transcription", title: FL("AI 字幕识别"), size: FlayerMetrics.utilityTranscriptionSize.nsSize, minSize: FlayerMetrics.utilityTranscriptionMinimum.nsSize, parent: session.window) {
            FlayerTranscriptionPanel(session: session, state: state)
        }
        // The step list and the status appear after the window is open: the window grows to show them, never shrinks.
        state.needsRoom = { [weak state] in
            guard let state else { return }
            FlayerUtilityWindows.growToFit(id: "transcription") { FlayerTranscriptionPanel(session: session, state: state) }
        }
    }

    /// The engine a translation after the transcription would use: the one last chosen for translation.
    private var translationEngine: FlayerTranslationEngine { snapshot?.engine ?? FlayerTranslationEngine(rawValue: storedEngine) ?? .apple }

    /// Why a translation could not start with the chosen engine (nothing entered in 设置 › 字幕翻译 yet); nil when nothing is missing.
    private var engineProblem: String? {
        switch translationEngine {
        case .openAICompatible: return OpenAICompatiblePreferences.summary() == nil ? FL("还没有填写接口地址和模型名，请先在设置中填写。") : nil
        case .deepLX:
            let address = UserDefaults.standard.string(forKey: "flayer.translate.deeplxEndpoint") ?? ""
            return DeepLXConfiguration.validatedEndpoint(address) == nil && !isSnapshot ? FL("请配置有效的 DeepLX HTTPS 地址；本机服务可使用 HTTP。") : nil
        case .apple: return nil
        }
    }

    /// A run with the translation switched on reports in the card of its steps; everything else in the status row under the form.
    private var reportsInCard: Bool { state.run?.translates == true && state.message != nil }

    private func modelName(_ url: URL) -> String { WhisperModelCatalog.entry(forFileName: url.lastPathComponent)?.displayName ?? url.lastPathComponent }

    private var modelItems: [(URL?, String)] {
        var list: [(URL?, String)] = state.models.map { (URL?.some($0), modelName($0)) }
        if let model = state.model, !state.models.contains(model) { list.append((model, modelName(model))) }
        return list.isEmpty ? [(nil, FL("未找到模型"))] : list
    }

    var body: some View {
        UtilityPanelPage(title: FL("AI 字幕识别"), status: reportsInCard ? nil : state.message) {
            Section(FL("识别引擎")) {
                // The pop-ups decide together whether they sit on the row or stack (D5); the long engine name is never cut.
                FlayerArrangementGroup {
                    SettingsPickerRow(title: FL("引擎"), selection: $state.engine,
                                      items: [(TranscriptionState.Engine.whisper, FL("Whisper.cpp（本机，支持 Metal 加速）")),
                                              (TranscriptionState.Engine.apple, FL("Apple 语音识别（本机）"))])
                    if state.engine == .whisper {
                        SettingsPickerRow(title: FL("模型"), selection: $state.model, items: modelItems)
                        // Three capsules, each as wide as its text; a row too narrow for them wraps (G2c).
                        FlayerFlowLayout(spacing: FlayerSpace.sm) {
                            SettingsButton(FL("选择模型文件…")) { chooseModel() }
                            SettingsButton(FL("打开模型文件夹")) {
                                try? FileManager.default.createDirectory(at: state.modelFolder, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(state.modelFolder)
                            }
                            SettingsButton(FL("刷新")) { state.refreshModels() }
                        }
                        SettingsNote(text: FL("可以在设置 › 扩展 › 已下载模型中下载和管理模型，也可以把 whisper.cpp 模型文件放进模型文件夹。"))
                    }
                    SettingsPickerRow(title: FL("语言"), selection: $state.language, items: languages)
                }
            }
            TranscriptionTranslateSection(session: session, translates: $state.translates, target: $state.targetLanguage, mode: $state.mode,
                                          engine: translationEngine, problem: engineProblem)
            Section(FL("当前媒体")) {
                LabeledContent(FL("文件"), value: currentLocalMedia(session)?.lastPathComponent ?? FL("未播放本地文件"))
                if let run = state.run, run.translates {
                    TranscriptionStepList(state: run)
                    if reportsInCard, let message = state.message {
                        TranscriptionRunNotice(message: message, failed: run.failedStep != nil,
                                               fileNames: [run.transcriptFile, run.translatedFile].compactMap { $0?.lastPathComponent })
                    }
                } else if let progress = state.progress {
                    ProgressView(value: progress) { Text(FL("正在识别… \(Int(progress * 100))%")) }
                }
                if state.isRunning {
                    HStack { Spacer(); SettingsButton(FL("取消"), role: .cancel) { state.cancel() } }
                } else {
                    buttons
                }
            }
        }
        .onAppear { if !isSnapshot { state.refreshModels() } }
    }

    /// 开始识别 and, after a translation that failed, 重试翻译 beside it.
    @ViewBuilder private var buttons: some View {
        let blocked = state.translates && engineProblem != nil
        let start = SettingsButton(FL("开始识别并加载字幕"), prominent: true, isDefault: true) {
            state.start(session, translation: translationEngine, window: FlayerUtilityWindows.window(id: "transcription"))
        }.disabled(blocked)
        if state.canRetryTranslation {
            FlayerAdaptivePair {
                SettingsButton(FL("重试翻译")) { state.retryTranslation(session, translation: translationEngine) }.disabled(blocked)
            } second: { start }
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            HStack { Spacer(); start }
        }
    }

    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        panel.directoryURL = state.modelFolder
        if panel.runModal() == .OK, let url = panel.url { state.model = url }
    }
}

// MARK: - 弹弹play

@MainActor
private final class DandanplayState: ObservableObject {
    @Published var appID = ""
    @Published var appSecret = ""
    @Published var configured = false
    @Published var busy = false
    @Published var candidates: [DandanplayMatchCandidate] = []
    /// The file a fingerprint match was made for; loading those candidates onto another file is
    /// refused. Name searches are not tied to a file (nil).
    var candidatesMedia: URL?
    @Published var selected: Int64?
    @Published var query = ""
    @Published var episode = ""
    @Published var message: String?
    let store = DandanplayKeychainStore()
    lazy var service = DandanplayService(credentials: store)

    init(snapshot: FlayerDandanplaySnapshot? = nil) {
        guard let snapshot else { return }
        configured = snapshot.configured; busy = snapshot.busy; candidates = snapshot.candidates; selected = snapshot.selected
        query = snapshot.query; episode = snapshot.episode; message = snapshot.message
    }

    func refresh() {
        guard !FlayerUITestEnvironment.requested else { configured = false; message = FL("GUI 验收使用隔离数据，尚未配置真实服务凭据"); return }
        Task { @MainActor in configured = ((try? await store.loadCredentials()) ?? nil) != nil }
    }

    func save() {
        guard !FlayerUITestEnvironment.requested else { message = FL("GUI 隔离验收不读取或写入真实服务凭据"); return }
        do {
            try store.save(DandanplayCredentials(appID: appID.trimmingCharacters(in: .whitespaces), appSecret: appSecret.trimmingCharacters(in: .whitespaces)))
            appID = ""; appSecret = ""
            message = FL("凭据已保存到钥匙串")
            refresh()
        } catch { message = FL("保存失败：\(error.localizedDescription)") }
    }

    func remove() {
        guard !FlayerUITestEnvironment.requested else { message = FL("GUI 隔离验收不读取或写入真实服务凭据"); return }
        do { try store.save(nil); message = FL("凭据已移除"); refresh() } catch { message = FL("移除失败：\(error.localizedDescription)") }
    }

    func match(_ session: FlayerSession) {
        guard let media = currentLocalMedia(session) else { message = FL("请先播放一个本地视频文件"); return }
        let playing = session.model.media?.sourceURL
        run {
            let result = try await self.service.match(file: media, duration: session.model.duration ?? 0)
            self.candidates = result.candidates
            self.candidatesMedia = playing
            self.selected = result.isMatched ? result.candidates.first?.episodeID : nil
            self.message = result.candidates.isEmpty ? FL("没有匹配结果，可以按作品名搜索") : (result.isMatched ? FL("已精确匹配") : FL("请从候选中选择剧集"))
        }
    }

    func search() {
        let name = query.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        run {
            let result = try await self.service.search(anime: name, episode: self.episode.isEmpty ? nil : self.episode)
            self.candidates = result.candidates
            self.candidatesMedia = nil
            self.selected = nil
            self.message = result.candidates.isEmpty ? FL("没有搜索结果") : FL("找到 \(result.candidates.count) 个剧集")
        }
    }

    func load(_ session: FlayerSession) {
        guard let id = selected, let candidate = candidates.first(where: { $0.episodeID == id }),
              let media = session.model.media?.sourceURL else { return }
        guard candidatesMedia == nil || media == candidatesMedia else {
            message = FL("播放的文件已经变了，请为当前文件重新匹配或搜索")
            return
        }
        let load = session.beginDanmakuLoad()
        run {
            let result = try await self.service.comments(episodeID: id, shift: candidate.shift)
            // The download can outlast the episode: comments only attach to the file they were requested for.
            guard session.applyDanmaku(result.items, title: candidate.animeTitle + " " + candidate.episodeTitle, for: media, load: load) else {
                self.message = FL("播放的文件已经变了，没有加载这批弹幕")
                return
            }
            session.controller.commandRuntime?.videoService?.pictureEffects.noteDandanplayMatch(type: candidate.type, media: media)
            self.message = FL("已加载 \(result.items.count) 条弹幕") + (result.rejectedCount > 0 ? FL("（过滤 \(result.rejectedCount) 条）") : "")
        }
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !FlayerUITestEnvironment.requested else { message = FL("GUI 隔离验收尚未配置真实服务凭据"); return }
        busy = true; message = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await body() } catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }
}

/// What a snapshot puts into the dandanplay panel (saved credentials, candidates, a message) instead of reading the keychain.
struct FlayerDandanplaySnapshot {
    var configured = false
    var busy = false
    var candidates: [DandanplayMatchCandidate] = []
    var selected: Int64?
    var query = ""
    var episode = ""
    var message: String?
}

struct FlayerDandanplayPanel: View {
    let session: FlayerSession
    @StateObject private var state: DandanplayState
    private let isSnapshot: Bool
    @Environment(\.flayerTextScale) private var textScale

    init(session: FlayerSession, snapshot: FlayerDandanplaySnapshot? = nil) {
        self.session = session
        _state = StateObject(wrappedValue: DandanplayState(snapshot: snapshot))
        isSnapshot = snapshot != nil
    }

    static func show(session: FlayerSession) {
        FlayerUtilityWindows.present(id: "dandanplay", title: FL("弹弹play 弹幕"), size: FlayerMetrics.utilityDandanplaySize.nsSize, minSize: FlayerMetrics.utilityDandanplayMinimum.nsSize, parent: session.window) {
            FlayerDandanplayPanel(session: session)
        }
    }

    var body: some View {
        let column = PanelFieldRow.column(for: ["AppId", "AppSecret", FL("作品名"), FL("集数")], textScale: textScale)
        UtilityPanelPage(title: FL("弹弹play 弹幕"), isBusy: state.busy, status: state.message) {
            Section(FL("开放平台凭据")) {
                if state.configured {
                    LabeledContent("AppId / AppSecret") {
                        HStack(spacing: FlayerSpace.md) {
                            Label(FL("已保存"), systemImage: "checkmark.circle.fill").foregroundStyle(FlayerPalette.success)
                            SettingsButton(FL("移除")) { state.remove() }
                        }
                    }
                } else {
                    PanelFieldRow(label: "AppId", column: column, placeholder: FL("开放平台 AppId"), text: $state.appID)
                    PanelFieldRow(label: "AppSecret", column: column, placeholder: FL("开放平台 AppSecret"), text: $state.appSecret, isSecure: true)
                    HStack {
                        Spacer()
                        SettingsButton(FL("保存到钥匙串"), prominent: true) { state.save() }.disabled(state.appID.isEmpty || state.appSecret.isEmpty)
                    }
                }
            }
            Section(FL("匹配剧集")) {
                LabeledContent(FL("当前文件"), value: currentLocalMedia(session)?.lastPathComponent ?? FL("未播放本地文件"))
                HStack {
                    Spacer()
                    SettingsButton(FL("按文件指纹自动匹配")) { state.match(session) }.disabled(!state.configured || state.busy)
                }
                PanelFieldRow(label: FL("作品名"), column: column, placeholder: FL("作品名，例如 葬送的芙莉莲"), text: $state.query)
                PanelFieldRow(label: FL("集数"), column: column, placeholder: FL("集数"), text: $state.episode, fieldWidth: FlayerMetrics.utilityShortFieldWidth,
                                trailing: AnyView(SettingsButton(FL("搜索"), prominent: true) { state.search() }
                                    .disabled(!state.configured || state.busy || state.query.isEmpty)))
            }
            if !state.candidates.isEmpty {
                Section(FL("候选剧集")) {
                    Picker(FL("剧集"), selection: $state.selected) {
                        Text(FL("请选择")).tag(Int64?.none)
                        ForEach(state.candidates) { candidate in
                            Text("\(candidate.animeTitle) · \(candidate.episodeTitle)").tag(Int64?.some(candidate.episodeID))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    HStack {
                        Spacer()
                        SettingsButton(FL("加载弹幕"), prominent: true, isDefault: true) { state.load(session) }.disabled(state.selected == nil || state.busy)
                    }
                }
            }
            if let current = session.ui.vodDanmaku {
                Section(FL("已加载")) {
                    LabeledContent(current.title, value: FL("\(current.items.count) 条"))
                    HStack {
                        Spacer()
                        SettingsButton(FL("卸载弹幕")) { session.ui.vodDanmaku = nil }
                    }
                }
            }
        }
        .onAppear { if !isSnapshot { state.refresh() } }
    }
}

private extension CGSize {
    var nsSize: NSSize { NSSize(width: width, height: height) }
}
