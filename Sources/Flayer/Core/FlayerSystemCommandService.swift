import AppKit
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// State and behaviour for classic 打开 / 播放 / 收尾处理 / 捕获 / 播放列表 commands
/// that are not plain property writes: end-of-playback actions, timers, the play queue,
/// capture folders and naming, screen-saver prevention, chapter skipping and VapourSynth.
@MainActor
@Observable
public final class FlayerSystemCommandService {
    public enum FinishAction: String, Codable, Sendable { case none, exitAfterCurrent, exitAfterAll, powerAfterCurrent, powerAfterAll }
    public enum PowerAction: String, Codable, Sendable { case shutdown, sleep }
    public enum TimedAction: String, Codable, Sendable { case exit, sleep, shutdown }
    public enum Seamless: String, Codable, Sendable { case none, preload, combine }
    public enum CaptureKind: String, Sendable { case image, video, audio }

    public struct Preferences: Codable, Equatable, Sendable {
        public var imageFolder: String?
        public var videoFolder: String?
        public var audioFolder: String?
        public var imageInPlayFolder = false
        public var videoInPlayFolder = false
        public var audioInPlayFolder = false
        public var imageNameDateTime = true
        public var imageNamePlaybackTime = true
        public var imageIncludeSubtitles = true
        public var imageCorrectAspect = true
        public var finishAction: FinishAction = .none
        public var powerAction: PowerAction = .sleep
        public var rememberFinishAction = false
        public var seamless: Seamless = .none
        public var similarFiles: SimilarFilesPolicy = .similar
        public var preventScreensaver = true
        public var closeAtEnd = false
        public var deleteAfterPlay = false
        public var keyframeSeek = false
        public var skipChapters = false
        public var abListInFolder = false
        public var vapoursynthEnabled = false
        public var vapoursynthScript: String?
        public var timerAt: Date?
        public var timerAtEnabled = false
        public var idleMinutes = 60
        public var idleEnabled = false
        public var timedAction: TimedAction = .exit
        public init() {}
        public init(from decoder: Decoder) throws {
            let d = Preferences()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
            imageFolder = v(.imageFolder, d.imageFolder); videoFolder = v(.videoFolder, d.videoFolder); audioFolder = v(.audioFolder, d.audioFolder)
            imageInPlayFolder = v(.imageInPlayFolder, d.imageInPlayFolder); videoInPlayFolder = v(.videoInPlayFolder, d.videoInPlayFolder)
            audioInPlayFolder = v(.audioInPlayFolder, d.audioInPlayFolder); imageNameDateTime = v(.imageNameDateTime, d.imageNameDateTime)
            imageNamePlaybackTime = v(.imageNamePlaybackTime, d.imageNamePlaybackTime); imageIncludeSubtitles = v(.imageIncludeSubtitles, d.imageIncludeSubtitles)
            imageCorrectAspect = v(.imageCorrectAspect, d.imageCorrectAspect); finishAction = v(.finishAction, d.finishAction)
            powerAction = v(.powerAction, d.powerAction); rememberFinishAction = v(.rememberFinishAction, d.rememberFinishAction)
            seamless = v(.seamless, d.seamless); similarFiles = v(.similarFiles, d.similarFiles); preventScreensaver = v(.preventScreensaver, d.preventScreensaver)
            closeAtEnd = v(.closeAtEnd, d.closeAtEnd); deleteAfterPlay = v(.deleteAfterPlay, d.deleteAfterPlay); keyframeSeek = v(.keyframeSeek, d.keyframeSeek)
            skipChapters = v(.skipChapters, d.skipChapters); abListInFolder = v(.abListInFolder, d.abListInFolder)
            vapoursynthEnabled = v(.vapoursynthEnabled, d.vapoursynthEnabled); vapoursynthScript = v(.vapoursynthScript, d.vapoursynthScript)
            timerAt = v(.timerAt, d.timerAt); timerAtEnabled = v(.timerAtEnabled, d.timerAtEnabled); idleMinutes = v(.idleMinutes, d.idleMinutes)
            idleEnabled = v(.idleEnabled, d.idleEnabled); timedAction = v(.timedAction, d.timedAction)
        }
    }

    static let defaultsKey = "flayer.system.commands.v1"
    nonisolated public static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "idx", "smi", "sami", "sup", "lrc", "ttml"]
    nonisolated public static let skippableChapter = #"(?i)^\s*(op|ed|opening|ending|intro|outro|credits?|preview|recap|片头|片尾|预告|前情提要|オープニング|エンディング)\b"#  // l10n-ignore

    public private(set) var preferences: Preferences
    public private(set) var queue: [UUID] = []
    public private(set) var lastCapture: URL?
    @ObservationIgnored private weak var coordinator: PlaybackCoordinator?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored var assertionLabel = FL("Flayer 正在播放视频")
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastSkippedChapter: Int?
    @ObservationIgnored private var countdownActive = false
    /// Exit is routed through here so tests can observe it instead of terminating.
    @ObservationIgnored var terminate: () -> Void = { NSApp.terminate(nil) }
    /// Tests replace final execution; the cancellable countdown remains a
    /// separate step, so no test needs to invoke real sleep or shutdown.
    @ObservationIgnored var powerExecutor: ((TimedAction) -> Void)?
    @ObservationIgnored var powerConfirmation: ((TimedAction, String) -> Bool)?

    public init(coordinator: PlaybackCoordinator, defaults: UserDefaults = .standard) {
        self.coordinator = coordinator
        self.defaults = defaults
        var stored = (defaults.data(forKey: Self.defaultsKey)).flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        if !stored.rememberFinishAction { stored.finishAction = .none }
        if let at = stored.timerAt, at < Date() { stored.timerAtEnabled = false }
        preferences = stored
        coordinator.configuration.similarFiles = stored.similarFiles
        coordinator.preloadsNextItem = stored.seamless == .preload
        applyVapoursynthConfiguration()
        coordinator.onPlaybackFinished = { [weak self] queueFinished in self?.playbackFinished(queueFinished: queueFinished) ?? false }
        observePlayback()
        rescheduleTimer()
    }

    deinit {
        timer?.invalidate()
        if assertion != 0 { IOPMAssertionRelease(assertion) }
    }

    private var services: CommandMPVServices? { coordinator?.commandRuntime?.mpvServices }

    func update(_ change: (inout Preferences) -> Void) {
        change(&preferences)
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    public func mediaDidOpen() async {
        guard let services, services.isAvailable else { return }
        try? await services.set("hr-seek", preferences.keyframeSeek ? "no" : "default")
        try? await services.set("prefetch-playlist", flag: preferences.seamless == .preload)
        lastSkippedChapter = nil
        if preferences.abListInFolder { importABList() }
    }

    // MARK: Screen saver and chapter skipping

    private func observePlayback() {
        guard let model = coordinator?.model else { return }
        withObservationTracking {
            _ = model.phase; _ = model.currentChapterIndex
            playbackStateChanged()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observePlayback()
            }
        }
    }

    private func playbackStateChanged() {
        guard let model = coordinator?.model else { return }
        let playing: Bool
        switch model.phase { case .playing, .buffering: playing = true; default: playing = false }
        let wantsAssertion = playing && preferences.preventScreensaver && model.media?.isAudioOnly != true
        if wantsAssertion, assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        assertionLabel as CFString, &assertion)
        } else if !wantsAssertion, assertion != 0 {
            IOPMAssertionRelease(assertion); assertion = 0
        }
        if preferences.skipChapters, playing, let index = model.currentChapterIndex, index != lastSkippedChapter,
           model.chapters.indices.contains(index), model.chapters[index].title.range(of: Self.skippableChapter, options: .regularExpression) != nil {
            lastSkippedChapter = index
            let target = model.chapters.indices.contains(index + 1) ? model.chapters[index + 1].start : model.duration
            if let target { coordinator?.seek(.absolute(target)); notify(FL("已跳过章节「\(model.chapters[index].title)」")) }
        }
    }

    public var isPreventingScreensaver: Bool { assertion != 0 }

    // MARK: End of playback

    /// Called by the coordinator before it advances; true keeps it from advancing.
    func playbackFinished(queueFinished: Bool) -> Bool {
        guard let c = coordinator else { return false }
        if preferences.deleteAfterPlay, let finished = c.originalSource?.url, finished.isFileURL {
            let urls = [finished] + Self.relatedSubtitles(of: finished)
            for url in urls { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
            notify(FL("已将播放完的文件移到废纸篓"))
        }
        if let next = queue.first {
            queue.removeFirst()
            if let index = c.playlist.items.firstIndex(where: { $0.id == next }) { c.playlist.play(at: index); return true }
        }
        switch preferences.finishAction {
        case .exitAfterCurrent:
            terminate(); return true
        case .exitAfterAll where queueFinished:
            terminate(); return true
        case .powerAfterCurrent:
            runPower(preferences.powerAction == .sleep ? .sleep : .shutdown, reason: FL("当前文件播放完毕")); return true
        case .powerAfterAll where queueFinished:
            runPower(preferences.powerAction == .sleep ? .sleep : .shutdown, reason: FL("播放列表全部播放完毕")); return true
        default: break
        }
        if preferences.closeAtEnd, queueFinished { c.close(); return true }
        return false
    }

    nonisolated public static func relatedSubtitles(of media: URL) -> [URL] {
        let folder = media.deletingLastPathComponent(), stem = media.deletingPathExtension().lastPathComponent.lowercased()
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { url in
            guard subtitleExtensions.contains(url.pathExtension.lowercased()) else { return false }
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            return name == stem || name.hasPrefix(stem + ".")
        }
    }

    public func enqueue(_ ids: [UUID]) {
        queue += ids.filter { !queue.contains($0) }
    }

    public func clearQueue() { queue.removeAll() }

    // MARK: Timers (在指定时间 / 无操作)

    public func setTimer(at date: Date?, enabled: Bool, action: TimedAction) {
        update { $0.timerAt = date; $0.timerAtEnabled = enabled && date != nil; $0.timedAction = action }
        rescheduleTimer()
    }

    public func setIdle(minutes: Int, enabled: Bool, action: TimedAction) {
        update { $0.idleMinutes = max(1, min(minutes, 24 * 60)); $0.idleEnabled = enabled; $0.timedAction = action }
        rescheduleTimer()
    }

    private func rescheduleTimer() {
        timer?.invalidate(); timer = nil
        guard preferences.timerAtEnabled || preferences.idleEnabled else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTimers() }
        }
    }

    private func checkTimers() {
        if preferences.timerAtEnabled, let at = preferences.timerAt, Date() >= at {
            update { $0.timerAtEnabled = false }
            runTimed(reason: FL("已到预定时间 ") + FlayerFileFacts.clock(at))
        } else if preferences.idleEnabled {
            let anyEvent = CGEventType(rawValue: ~0) ?? .null
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
            if idle >= Double(preferences.idleMinutes * 60) {
                update { $0.idleEnabled = false }
                runTimed(reason: FL("已有 \(preferences.idleMinutes) 分钟没有操作"))
            }
        }
        if !preferences.timerAtEnabled && !preferences.idleEnabled { timer?.invalidate(); timer = nil }
    }

    private func runTimed(reason: String) {
        switch preferences.timedAction {
        case .exit: runPower(.exit, reason: reason)
        case .sleep: runPower(.sleep, reason: reason)
        case .shutdown: runPower(.shutdown, reason: reason)
        }
    }

    public func timerTitle() -> String {
        guard preferences.timerAtEnabled, let at = preferences.timerAt else { return FL("在指定时间关机/退出") }
        return FL("在 \(FlayerFileFacts.clock(at)) \(actionTitle(preferences.timedAction))")
    }

    public func idleTitle() -> String {
        preferences.idleEnabled ? FL("\(preferences.idleMinutes) 分钟内无操作则\(actionTitle(preferences.timedAction))") : FL("一段时间无操作则关机/退出")
    }

    private func actionTitle(_ action: TimedAction) -> String {
        switch action { case .exit: return FL("退出"); case .sleep: return FL("睡眠"); case .shutdown: return FL("关机") }
    }

    /// Power actions always pass a cancellable 30-second countdown first.
    func runPower(_ action: TimedAction, reason: String) {
        guard !countdownActive else { return }
        if action == .exit, reason.isEmpty { terminate(); return }
        if let powerConfirmation {
            if powerConfirmation(action, reason) { executePower(action) }
            return
        }
        countdownActive = true
        defer { countdownActive = false }
        let alert = NSAlert()
        let verb = actionTitle(action)
        alert.messageText = FL("\(reason)，30 秒后\(verb)")
        alert.informativeText = FL("点“取消”保持当前状态。")
        alert.addButton(withTitle: FL("立即\(verb)"))
        alert.addButton(withTitle: FL("取消"))
        var remaining = 30
        let tick = Timer(timeInterval: 1, repeats: true) { timer in
            MainActor.assumeIsolated {
                remaining -= 1
                alert.messageText = FL("\(reason)，\(remaining) 秒后\(verb)")
                if remaining <= 0 { timer.invalidate(); NSApp.stopModal(withCode: .alertFirstButtonReturn) }
            }
        }
        RunLoop.main.add(tick, forMode: .modalPanel)
        let response = alert.runModal()
        tick.invalidate()
        guard response == .alertFirstButtonReturn else { notify(FL("已取消\(verb)")); return }
        executePower(action)
    }

    private func executePower(_ action: TimedAction) {
        if let powerExecutor { powerExecutor(action); return }
        switch action {
        case .exit: terminate()
        case .sleep:
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); process.arguments = ["sleepnow"]
            try? process.run()
        case .shutdown:
            var error: NSDictionary?
            NSAppleScript(source: "tell application \"System Events\" to shut down")?.executeAndReturnError(&error)
            if error != nil { notify(FL("关机需要在“系统设置 › 隐私与安全性 › 自动化”中允许 Flayer 控制“System Events”")) }
        }
    }

    // MARK: Capture folders and names

    public func captureFolder(_ kind: CaptureKind) -> URL {
        let (configured, inPlay, standard): (String?, Bool, FileManager.SearchPathDirectory) = {
            switch kind {
            case .image: return (preferences.imageFolder, preferences.imageInPlayFolder, .picturesDirectory)
            case .video: return (preferences.videoFolder, preferences.videoInPlayFolder, .moviesDirectory)
            case .audio: return (preferences.audioFolder, preferences.audioInPlayFolder, .musicDirectory)
            }
        }()
        if inPlay, let media = coordinator?.originalSource?.url, media.isFileURL,
           FileManager.default.isWritableFile(atPath: media.deletingLastPathComponent().path) {
            return media.deletingLastPathComponent()
        }
        if let configured { return URL(fileURLWithPath: configured, isDirectory: true) }
        return FileManager.default.urls(for: standard, in: .userDomainMask).first!.appendingPathComponent("Flayer", isDirectory: true)
    }

    public func setCaptureFolder(_ kind: CaptureKind, _ url: URL?) {
        update {
            switch kind {
            case .image: $0.imageFolder = url?.path
            case .video: $0.videoFolder = url?.path
            case .audio: $0.audioFolder = url?.path
            }
        }
    }

    /// "<media> 2026-10-30 21.05.33 [00.12.34.500].png" following the naming toggles.
    public func captureFileName(extension ext: String) -> String {
        let base = coordinator?.model.media?.sourceURL?.deletingPathExtension().lastPathComponent ?? coordinator?.model.media?.title ?? "Flayer"
        var parts = [base]
        if preferences.imageNameDateTime {
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            parts.append(formatter.string(from: Date()))
        }
        if preferences.imageNamePlaybackTime, let position = coordinator?.model.position {
            let ms = Int((position * 1000).rounded())
            parts.append(String(format: "[%02d.%02d.%02d.%03d]", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000))
        }
        if parts.count == 1 { parts.append(UUID().uuidString.prefix(8).lowercased()) }
        let safe = parts.joined(separator: " ").replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        var url = URL(fileURLWithPath: safe + "." + ext)
        var index = 2
        let folder = captureFolder(.image)
        while pendingCaptureNames.contains(url.lastPathComponent)
                || FileManager.default.fileExists(atPath: folder.appendingPathComponent(url.lastPathComponent).path) {
            url = URL(fileURLWithPath: "\(safe) (\(index)).\(ext)"); index += 1
        }
        return url.lastPathComponent
    }

    /// Names given to captures that are still being written. Two snapshots in the same second
    /// at the same position would otherwise get the same name, and the second publish would fail.
    private var pendingCaptureNames: Set<String> = []

    /// A capture name that stays taken until `releaseCaptureFileName` (call it once the file is written or the capture failed).
    public func reserveCaptureFileName(extension ext: String) -> String {
        let name = captureFileName(extension: ext)
        pendingCaptureNames.insert(name)
        return name
    }

    public func releaseCaptureFileName(_ name: String) { pendingCaptureNames.remove(name) }

    func noteCapture(_ url: URL) { lastCapture = url }

    public func deleteLastCapture() throws -> URL? {
        guard let url = lastCapture, FileManager.default.fileExists(atPath: url.path) else { return nil }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        lastCapture = nil
        return url
    }

    // MARK: A-B list beside the media

    private var abListURL: URL? {
        guard let media = coordinator?.originalSource?.url, media.isFileURL else { return nil }
        return media.deletingPathExtension().appendingPathExtension("flayer-ab.json")
    }

    public func exportABList() throws {
        guard let url = abListURL, let presets = coordinator?.playbackRanges.presets() else { return }
        let data = try JSONEncoder().encode(presets)
        try data.write(to: url, options: .atomic)
    }

    private func importABList() {
        guard let url = abListURL, let data = try? Data(contentsOf: url),
              let presets = try? JSONDecoder().decode([PlaybackABPreset].self, from: data) else { return }
        try? coordinator?.playbackRanges.replaceABPresets(presets)
    }

    // MARK: Seamless playback

    public func setSeamless(_ mode: Seamless) async throws {
        update { $0.seamless = mode }
        try? await services?.set("prefetch-playlist", flag: mode == .preload)
        coordinator?.preloadsNextItem = mode == .preload
        guard mode == .combine, let c = coordinator else { return }
        let files = c.playlist.items.map(\.url).filter(\.isFileURL)
        guard files.count > 1 else { notify(FL("播放列表里至少需要两个本地文件才能合并播放")); return }
        _ = try await c.timeline.open(files.map { PlaybackTimelineSegment(source: $0) }, title: FL("合并播放（\(files.count) 个文件）"))
    }

    // MARK: VapourSynth (AviSynth 替代)

    public static var vapoursynthFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer/VapourSynth", isDirectory: true)
    }

    private func applyVapoursynthConfiguration() {
        guard let c = coordinator else { return }
        if preferences.vapoursynthEnabled, let script = preferences.vapoursynthScript, FileManager.default.fileExists(atPath: script) {
            let quoted = "%\(script.utf8.count)%" + script
            c.configuration.extraMPVVideoFilter = "vapoursynth=file=" + quoted
        } else {
            c.configuration.extraMPVVideoFilter = nil
        }
    }

    public func setVapoursynth(enabled: Bool, script: URL?) async throws {
        update { $0.vapoursynthEnabled = enabled; if let script { $0.vapoursynthScript = script.path } }
        applyVapoursynthConfiguration()
        try await coordinator?.applyComposedVideoFilters()
    }

    // MARK: Helpers

    private func notify(_ text: String) { coordinator?.commandRuntime?.notify(text) }
}
