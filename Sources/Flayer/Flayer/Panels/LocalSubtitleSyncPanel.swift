import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension FlayerMetrics {
    static let utilitySubtitleSyncSize = CGSize(width: 560, height: 600)
    static let utilitySubtitleSyncMinimum = CGSize(width: 480, height: 460)
}

/// The window that estimates how far a whole .srt file is off from the sound of the video being played, lets the person listen to a few
/// lines at the proposed time, and saves the shifted copy as a new file. It never changes the original file.
enum LocalSubtitleSyncPanel {
    static let windowID = "subtitle-sync"

    /// Whether the window may open under `p` (the master switch and its own switch).
    static func isAllowed(_ p: FlayerPreferences) -> Bool { p.allowsLocal(.subtitleSync) }

    /// Opens the window (or brings the open one forward and lets it look at the video that plays now). With the switch off nothing opens.
    @MainActor static func present(session: FlayerSession) { present(session: session, preferences: FlayerPreferencesStore.shared.value) }

    /// The same, under the given preferences (the tests).
    @MainActor static func present(session: FlayerSession, preferences: FlayerPreferences) {
        guard isAllowed(preferences) else { return }
        if let window = FlayerUtilityWindows.window(id: windowID), let open = LocalSubtitleSyncRegistry.controller {
            open.refreshTarget()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = LocalSubtitleSyncController(session: session)
        LocalSubtitleSyncRegistry.controller = controller
        FlayerUtilityWindows.present(id: windowID, title: FL("语音对齐字幕"),
                                     size: NSSize(width: FlayerMetrics.utilitySubtitleSyncSize.width, height: FlayerMetrics.utilitySubtitleSyncSize.height),
                                     minSize: NSSize(width: FlayerMetrics.utilitySubtitleSyncMinimum.width, height: FlayerMetrics.utilitySubtitleSyncMinimum.height),
                                     sizingOptions: [], parent: session.window, stage: session.ui.stage, onClose: {
            controller.stopWatching()
            controller.cancel()
            if LocalSubtitleSyncRegistry.controller === controller { LocalSubtitleSyncRegistry.controller = nil }
        }) {
            LocalSubtitleSyncPanelLive(controller: controller)
        }
        if let window = FlayerUtilityWindows.window(id: windowID) {
            controller.startWatching(window: window)
        }
    }
}

/// The controller of the open window (there is at most one).
@MainActor enum LocalSubtitleSyncRegistry {
    static weak var controller: LocalSubtitleSyncController?
}

/// A title and a sentence for an error of a local analysis (the rules of each window map the errors to these).
struct LocalToolErrorCopy: Equatable {
    var title: String
    var message: String
}

/// The bar at the foot of the long-running local tool windows: the status on the left, the buttons on the right, fixed to the bottom of
/// the window so that they do not scroll away while an analysis runs. Idle it offers the primary (and an optional secondary) action,
/// busy only 取消.
struct LocalToolRunBar: View {
    struct Action {
        var title: String
        var enabled = true
        /// Return presses it (the primary action of a window that has no text field).
        var isDefault = true
        /// Esc presses it.
        var isCancel = false
        let action: () -> Void
    }

    let status: String?
    var statusIsWarning = false
    /// A second line that is always shown (a promise about what the result is, not a state).
    var note: String? = nil
    let isBusy: Bool
    var primary: Action? = nil
    var secondary: Action? = nil
    var cancel: (() -> Void)? = nil
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.md) {
                    statusView.frame(maxWidth: .infinity, alignment: .leading)
                    // The row was chosen because the buttons fit side by side: they must not be offered half of it and stack.
                    buttons(mayStack: false)
                }
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    statusView
                    buttons(mayStack: true).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if let note { Text(note).settingsCaption().fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, RoomMetrics.toolInset)
        .padding(.top, RoomMetrics.toolFooterGap)
        .padding(.bottom, RoomMetrics.toolFooterBottom)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: isBusy)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var statusView: some View {
        HStack(spacing: FlayerSpace.sm) {
            if isBusy { ProgressView().controlSize(.small).accessibilityLabel(status ?? "") }
            if let status {
                Text(status)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(statusIsWarning ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
    }

    @ViewBuilder private func buttons(mayStack: Bool) -> some View {
        if isBusy {
            if let cancel { FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true, action: cancel) }
        } else if let secondary, let primary {
            if mayStack {
                // Long titles stand one above the other; a row that cannot shrink would widen the whole window's content.
                ViewThatFits(in: .horizontal) {
                    buttonRow(secondary, primary)
                    VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                        secondaryButton(secondary)
                        primaryButton(primary)
                    }
                }
            } else {
                buttonRow(secondary, primary)
            }
        } else if let secondary {
            secondaryButton(secondary)
        } else if let primary {
            primaryButton(primary)
        }
    }

    private func buttonRow(_ secondary: Action, _ primary: Action) -> some View {
        HStack(spacing: RoomMetrics.heroActionGap) {
            secondaryButton(secondary)
            primaryButton(primary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func secondaryButton(_ action: Action) -> some View {
        FlayerPillButton(title: action.title, style: .secondary, isEnabled: action.enabled, isCancel: action.isCancel, action: action.action)
    }

    private func primaryButton(_ action: Action) -> some View {
        FlayerPillButton(title: action.title, style: .prominent, isEnabled: action.enabled, isDefault: action.isDefault, action: action.action)
    }
}

// MARK: - Rules

enum LocalSubtitleSyncRules {
    enum Stage { case preview, save, load }

    /// The most subtitle files the menu lists next to the video.
    static let maximumChoices = 20
    /// An offset smaller than this (in seconds) is no offset: nothing needs saving.
    static let alignedThreshold = 0.05

    /// One subtitle file the menu offers (the id is its path).
    struct SubtitleChoice: Equatable, Identifiable {
        let id: String
        let name: String
        var url: URL { URL(fileURLWithPath: id) }
    }

    /// One audio track the menu offers: the id is the track's 0-based place among the player's audio tracks that are not external files.
    struct AudioChoice: Equatable, Identifiable {
        let id: Int
        let title: String
    }

    struct Example: Equatable {
        var text: String
        var oldStart: Double
        var newStart: Double
    }

    /// What the window keeps of a preview of the kernel (the kernel's value itself stays in the controller).
    struct PreviewSummary: Equatable, Sendable {
        var offsetSeconds: Double
        var correlation: Double
        var supportingRegions: Int
        var examples: [Example]
        var isAligned: Bool { abs(offsetSeconds) < LocalSubtitleSyncRules.alignedThreshold }
    }

    struct SavedSummary: Equatable {
        enum Outcome: Equatable {
            case loaded
            /// Saved only (the person did not ask to load it).
            case savedOnly
            /// The video changed after the preview: the file is written, nothing is loaded.
            case notLoaded
            case loadFailed(String)
        }
        var fileName: String
        var outcome: Outcome
    }

    enum Phase: Equatable {
        case idle
        case analyzing(long: Bool)
        case result(PreviewSummary)
        case saved(SavedSummary)
        case failed(LocalToolErrorCopy)
    }

    // MARK: Eligibility and choices

    /// The window can work on a playing local file only.
    static func isEligible(_ media: LocalMediaTarget?) -> Bool { media != nil }

    /// The .srt files of the video's folder in the order of the menu: the ones whose name starts with the video's name first, then the
    /// rest, each group by name, at most 20 (the names come from the live layer's folder listing).
    static func subtitleChoices(near video: URL, in names: [String]) -> [String] {
        let stem = video.deletingPathExtension().lastPathComponent
        let subtitles = names.filter { !$0.hasPrefix(".") && ($0 as NSString).pathExtension.lowercased() == "srt" }
        func sorted(_ list: [String]) -> [String] { list.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
        let same = subtitles.filter { sharesStem($0, stem) }, others = subtitles.filter { !sharesStem($0, stem) }
        return Array((sorted(same) + sorted(others)).prefix(maximumChoices))
    }

    private static func sharesStem(_ name: String, _ stem: String) -> Bool {
        !stem.isEmpty && name.range(of: stem, options: [.anchored, .caseInsensitive]) != nil
    }

    /// The file the window chooses by itself: the first of `names` that starts with the video's name.
    static func preselected(_ names: [String], video: URL) -> String? {
        let stem = video.deletingPathExtension().lastPathComponent
        return names.first { sharesStem($0, stem) }
    }

    /// The audio tracks of the player in the order the kernel counts them (external audio files are not tracks of the container).
    static func audioChoices(_ tracks: [FlayerTrack]) -> [AudioChoice] {
        let audio = tracks.filter { $0.id.kind == .audio && !$0.isExternal }
        return audio.enumerated().map { index, track in
            let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return AudioChoice(id: index, title: title.isEmpty ? FL("音轨 \(index + 1)") : title)
        }
    }

    // MARK: Starting

    /// Whether the analysis can start and, when a person has something to do first, what that is.
    static func canStart(_ data: LocalSubtitleSyncData) -> (enabled: Bool, reason: String?) {
        guard data.video != nil else { return (false, nil) }
        if data.isAnalyzing { return (false, nil) }
        guard data.selectedSubtitle != nil else { return (false, FL("请先选择一份 .srt 字幕。")) }
        return (true, nil)
    }

    // MARK: Text

    /// "推后 1.4 秒", "提前 0.8 秒", or "不需要调整" under 0.05 seconds either way.
    static func offsetText(_ seconds: Double) -> String {
        guard abs(seconds) >= alignedThreshold else { return FL("不需要调整") }
        let amount = FlayerL10n.decimal("%.1f", abs(seconds))
        return seconds > 0 ? FL("推后 \(amount) 秒") : FL("提前 \(amount) 秒")
    }

    /// "0.62".
    static func correlationText(_ value: Double) -> String { FlayerL10n.decimal("%.2f", value) }

    /// "00:02:11.3": hours, minutes, seconds and a tenth, always at the same width so the old and the new time line up.
    static func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--:--.-" }
        let tenths = Int((seconds * 10).rounded(.down))
        let total = tenths / 10
        return String(format: "%02d:%02d:%02d.%d", total / 3600, (total % 3600) / 60, total % 60, tenths % 10)
    }

    /// "雾港的回声 第 3 集（已对齐）.srt" for an original of that name.
    static func defaultSaveName(for srt: URL) -> String {
        FL("\(srt.deletingPathExtension().lastPathComponent)（已对齐）") + ".srt"
    }

    /// The sentence a screen reader says once the preview is ready.
    static func announcement(_ summary: PreviewSummary) -> String {
        guard !summary.isAligned else { return FL("分析完成：字幕时间已经对齐") }
        let amount = FlayerL10n.decimal("%.1f", abs(summary.offsetSeconds))
        return summary.offsetSeconds > 0 ? FL("分析完成：字幕整体推后 \(amount) 秒") : FL("分析完成：字幕整体提前 \(amount) 秒")
    }

    /// The status line of the run bar and whether it is a warning.
    static func footer(_ data: LocalSubtitleSyncData) -> (text: String, warning: Bool) {
        switch data.phase {
        case .analyzing(let long): return (long ? FL("正在分析音频…（较长的视频需要几分钟）") : FL("正在分析音频…"), false)
        case .result(let summary): return (summary.isAligned ? FL("字幕时间已经对齐，不需要另存。") : FL("原字幕不会被修改。"), false)
        case .saved(let saved):
            switch saved.outcome {
            case .loaded: return (FL("已保存并载入。"), false)
            case .savedOnly: return (FL("已保存。"), false)
            case .notLoaded: return (FL("已保存。正在播放的视频已更换，没有载入。"), false)
            case .loadFailed: return (FL("已保存。"), false)
            }
        case .idle, .failed:
            if data.cancelled { return (FL("已取消分析，字幕没有修改。"), false) }
            if let reason = canStart(data).reason { return (reason, false) }
            return (FL("分析需要几十秒到几分钟。"), false)
        }
    }

    // MARK: Errors

    /// The title and sentence of an error of the stage (a cancellation shows nothing and never comes here).
    static func errorCopy(_ error: Error, stage: Stage) -> LocalToolErrorCopy {
        if stage == .load {
            return LocalToolErrorCopy(title: FL("已保存，但没有载入：\(error.localizedDescription)"), message: "")
        }
        if stage == .save, isFileExists(error) {
            return LocalToolErrorCopy(title: FL("同名文件已存在"), message: FL("请换一个名字。原有的文件不会被覆盖。"))
        }
        guard let signal = error as? LocalSignalError else { return generic(error, stage: stage) }
        switch (signal, stage) {
        case (.localFileRequired, .preview):
            return LocalToolErrorCopy(title: FL("无法分析这个文件"), message: FL("视频和字幕都必须是已下载到本机的普通文件。网盘占位文件、网络位置上的文件不能分析。"))
        case (.localFileRequired, _):
            return LocalToolErrorCopy(title: FL("无法保存到这里"), message: FL("新字幕只能保存到本机磁盘上的文件夹。"))
        case (.sourceChanged, .preview):
            return LocalToolErrorCopy(title: FL("文件在分析时被改动了"), message: FL("视频或字幕文件在分析过程中发生了变化。请重新开始分析。"))
        case (.sourceChanged, _):
            return LocalToolErrorCopy(title: FL("没有保存"), message: FL("分析之后视频或原字幕被改动过，新字幕没有写出。请重新分析。"))
        case (.decoderUnavailable, .preview):
            return LocalToolErrorCopy(title: FL("无法分析：没有找到 FFmpeg"), message: FL("语音对齐需要 FFmpeg 与 FFprobe，在 Flayer 的内置组件和系统路径里都没有找到。"))
        case (.unsupportedMedia, .preview):
            return LocalToolErrorCopy(title: FL("无法读取这条音轨"), message: LocalToolErrorCopy.sentences(FL("无法提取音频。"), FL("可以换一条音轨再试。")))
        case (.invalidSubtitle, .preview):
            return LocalToolErrorCopy(title: FL("无法读取这份字幕"), message: FL("字幕必须是 UTF-8 编码的 .srt，最大 2 MB、6000 条，时间不能超出视频长度。"))
        case (.insufficientSpeech, .preview):
            return LocalToolErrorCopy(title: FL("对白太少，无法对齐"), message: signal.localizedDescription)
        case (.ambiguousAlignment, .preview):
            return LocalToolErrorCopy(title: FL("无法对齐这份字幕"), message: signal.localizedDescription)
        case (.confirmNewSRT, .save):
            return LocalToolErrorCopy(title: FL("请换一个文件名"), message: FL("新字幕不能覆盖原字幕或视频，必须是新的 .srt 文件。"))
        default:
            // `invalidEpisodeGroup` belongs to the episode-patterns window, and the other cases cannot come out of the other stage.
            return generic(signal, stage: stage)
        }
    }

    private static func generic(_ error: Error, stage: Stage) -> LocalToolErrorCopy {
        stage == .save ? LocalToolErrorCopy(title: FL("没有保存"), message: FL("保存失败：\(error.localizedDescription)"))
                       : LocalToolErrorCopy(title: FL("无法分析"), message: error.localizedDescription)
    }

    /// The file the person named is there already (the kernel never replaces a file).
    static func isFileExists(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteFileExists { return true }
        if let posix = error as? POSIXError, posix.code == .EEXIST { return true }
        return false
    }
}

// MARK: - Data and actions

struct LocalSubtitleSyncData: Equatable {
    typealias Rules = LocalSubtitleSyncRules
    /// The name of the video; nil when no local video is playing.
    var video: String?
    var subtitles: [Rules.SubtitleChoice] = []
    var selectedSubtitle: Rules.SubtitleChoice.ID?
    var audioTracks: [Rules.AudioChoice] = []
    var selectedAudio = 0
    var phase: Rules.Phase = .idle
    /// A notice above the form (the video changed).
    var notice: String?
    /// The player still plays the analysed video, so a line can be played.
    var canAudition = false
    /// The folder of the video is being read.
    var loadingSubtitles = false
    /// The last analysis was cancelled (the status line says so until something else happens).
    var cancelled = false
    /// A shifted file is being written.
    var isSaving = false
    /// The numbers of the preview a saved file came from (the saved screen keeps showing them).
    var savedFrom: Rules.PreviewSummary?

    var isAnalyzing: Bool { if case .analyzing = phase { true } else { false } }
}

struct LocalSubtitleSyncActions {
    var chooseSubtitle: (LocalSubtitleSyncRules.SubtitleChoice.ID) -> Void = { _ in }
    var chooseOtherFile: () -> Void = {}
    var chooseAudio: (Int) -> Void = { _ in }
    var start: () -> Void = {}
    var cancel: () -> Void = {}
    var audition: (Int) -> Void = { _ in }
    var saveAs: () -> Void = {}
    var saveAndLoad: () -> Void = {}
    var reveal: () -> Void = {}
    var reset: () -> Void = {}
    var dismissNotice: () -> Void = {}
}

// MARK: - The window's content

struct LocalSubtitleSyncView: View {
    typealias Rules = LocalSubtitleSyncRules
    let data: LocalSubtitleSyncData
    var actions = LocalSubtitleSyncActions()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// The tag of the menu's last item (it opens a file chooser and is never the selection).
    private static let otherTag = "\u{0}other"

    var body: some View {
        UtilityPanelPage(title: FL("语音对齐字幕"), inRoom: true, form: { form }, footer: { runBar })
            .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.phase)
            .accessibilityElement(children: .contain)
    }

    // MARK: Footer

    @ViewBuilder private var runBar: some View {
        if data.video == nil {
            EmptyView()
        } else {
            let text = Rules.footer(data)
            switch data.phase {
            case .analyzing:
                LocalToolRunBar(status: text.text, isBusy: true, cancel: actions.cancel)
            case .result(let summary):
                LocalToolRunBar(status: text.text, isBusy: false,
                                primary: .init(title: FL("另存并载入"), enabled: !summary.isAligned && !data.isSaving, action: actions.saveAndLoad),
                                secondary: .init(title: FL("另存为新字幕…"), enabled: !summary.isAligned && !data.isSaving, action: actions.saveAs))
            case .saved:
                LocalToolRunBar(status: text.text, isBusy: false, primary: .init(title: FL("重新分析"), enabled: true, action: actions.reset))
            case .idle, .failed:
                LocalToolRunBar(status: text.text, statusIsWarning: text.warning, isBusy: false,
                                primary: .init(title: FL("开始分析"), enabled: Rules.canStart(data).enabled, action: actions.start))
            }
        }
    }

    // MARK: Form

    @ViewBuilder private var form: some View {
        if let video = data.video {
            if let notice = data.notice {
                let lines = notice.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                Section {} footer: {
                    FlayerInlineNotice(text: lines.dropFirst().first.map(String.init) ?? "",
                                       actions: [FlayerNoticeAction(title: FL("知道了"), action: actions.dismissNotice)],
                                       status: .warning, title: lines.first.map(String.init))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if case .failed(let copy) = data.phase {
                // The grouped form still paints a clear list row on macOS. Use UtilityPanelPage's rowless footer.
                Section {} footer: {
                    FlayerInlineNotice(text: copy.message, actions: [FlayerNoticeAction(title: FL("知道了"), action: actions.dismissNotice)],
                                       status: .warning, title: copy.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            fileSection(video)
            switch data.phase {
            case .result(let summary):
                resultSection(summary, saved: nil).transition(sectionTransition)
                examplesSection(summary).transition(sectionTransition)
            case .saved(let saved):
                if case .loadFailed(let reason) = saved.outcome {
                    Section { FlayerInlineNotice(text: FL("已保存，但没有载入：\(reason)")) }.transition(sectionTransition)
                }
                resultSection(data.savedFrom ?? Self.emptySummary, saved: saved).transition(sectionTransition)
            default:
                Section(FL("说明")) { Text(Self.explanation).fixedSize(horizontal: false, vertical: true) }.transition(sectionTransition)
            }
        } else {
            Section {
                FlayerEmptyState(symbol: "waveform", title: FL("没有可分析的本机视频"),
                                 message: FL("语音对齐只能用于正在播放的本机视频文件。先播放一个本机视频，再回到这里。"), scale: .small)
            }
        }
    }

    private static var explanation: String { FL("在本机分析声音里的对白与停顿，估算整份字幕需要整体提前或推后多少秒（12 秒以内）。不会上传声音，也不是语音识别；剪辑不同或变速的版本对不齐。原字幕文件不会被修改。") }
    private static let emptySummary = Rules.PreviewSummary(offsetSeconds: 0, correlation: 0, supportingRegions: 0, examples: [])

    private var sectionTransition: AnyTransition { FlayerMotion.transition(.fade, reduceMotion: reduceMotion) }

    private var subtitleBinding: Binding<String?> {
        Binding(get: { data.selectedSubtitle }, set: { choice in
            guard let choice else { return }
            if choice == Self.otherTag { actions.chooseOtherFile() } else { actions.chooseSubtitle(choice) }
        })
    }

    private var audioBinding: Binding<Int> { Binding(get: { data.selectedAudio }, set: { actions.chooseAudio($0) }) }

    private func fileSection(_ video: String) -> some View {
        Section(FL("文件")) {
            UtilityValueRow(title: FL("视频")) {
                Text(verbatim: video).lineLimit(1).truncationMode(.middle).help(video)
            }
            Picker(FL("字幕文件"), selection: subtitleBinding) {
                if data.loadingSubtitles {
                    Text(FL("正在查找字幕…")).tag(String?.none)
                } else {
                    if data.selectedSubtitle == nil { Text(FL("未选择")).tag(String?.none) }
                    ForEach(data.subtitles) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                    Divider()
                    Text(data.subtitles.isEmpty ? FL("选择…") : FL("其他文件…")).tag(Optional(Self.otherTag))
                }
            }
            .pickerStyle(.menu)
            .disabled(data.isAnalyzing || data.loadingSubtitles)
            if data.audioTracks.count > 1 {
                Picker(FL("音轨"), selection: audioBinding) {
                    ForEach(data.audioTracks) { Text(verbatim: $0.title).tag($0.id) }
                }
                .pickerStyle(.menu)
                .disabled(data.isAnalyzing)
            } else if let only = data.audioTracks.first {
                UtilityValueRow(title: FL("音轨")) { Text(verbatim: only.title).lineLimit(1).truncationMode(.tail) }
            }
            Text(FL("只支持 UTF-8 编码的 .srt 字幕，最大 2 MB、6000 条。")).settingsCaption().fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Result

    private func resultSection(_ summary: Rules.PreviewSummary, saved: Rules.SavedSummary?) -> some View {
        Section(FL("结果")) {
            let offset = Rules.offsetText(summary.offsetSeconds)
            UtilityValueRow(title: FL("整体偏移")) { Text(verbatim: offset).monospacedDigit() }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(FL("整体偏移"))
                .accessibilityValue(offset)
            let correlation = Rules.correlationText(summary.correlation)
            UtilityValueRow(title: FL("相关度")) { Text(verbatim: correlation).monospacedDigit() }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(FL("相关度"))
                .accessibilityValue(FL("\(correlation)，不是准确率"))
            Text(FL("表示声音与字幕时间的吻合程度，不是准确率。")).settingsCaption().fixedSize(horizontal: false, vertical: true)
            UtilityValueRow(title: FL("依据片段")) { Text(FL("\(summary.supportingRegions) 段")).monospacedDigit() }
            if let saved {
                HStack(spacing: FlayerSpace.md) {
                    Text(FL("已保存为 \(saved.fileName)")).lineLimit(2).truncationMode(.middle).help(saved.fileName)
                    Spacer(minLength: FlayerSpace.sm)
                    SettingsButton(FL("在访达中显示"), action: actions.reveal)
                }
            }
            Text(Self.explanation).settingsCaption().fixedSize(horizontal: false, vertical: true)
        }
    }

    private func examplesSection(_ summary: Rules.PreviewSummary) -> some View {
        Section(FL("试听例句")) {
            ForEach(Array(summary.examples.enumerated()), id: \.offset) { index, example in
                exampleRow(index, example)
            }
            Text(FL("试听会把播放器跳到这句新时间之前 1 秒并播放。听到的对白应与这句字幕一致。")).settingsCaption().fixedSize(horizontal: false, vertical: true)
        }
    }

    private func exampleRow(_ index: Int, _ example: Rules.Example) -> some View {
        let old = Rules.timecode(example.oldStart), new = Rules.timecode(example.newStart)
        return VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                Text(verbatim: example.text).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: FlayerSpace.sm)
                SettingsButton(FL("试听")) { actions.audition(index) }
                    .disabled(!data.canAudition)
                    .help(data.canAudition ? "" : FL("正在播放的不是这个视频。"))
            }
            Text(FL("原 \(old) → 新 \(new)")).settingsCaption().monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(example.text)
        .accessibilityValue(FL("原 \(old)，新 \(new)"))
        .accessibilityAction(named: FL("试听")) { if data.canAudition { actions.audition(index) } }
    }
}

// MARK: - Fixtures

/// Data for the render surfaces and the tests: no file is read, no analysis runs.
enum LocalSubtitleSyncFixture {
    typealias Rules = LocalSubtitleSyncRules

    static let video = "雾港的回声 第 3 集.mkv"  // l10n-ignore
    static let subtitles = [Rules.SubtitleChoice(id: "/fixture/雾港的回声/雾港的回声 第 3 集.srt", name: "雾港的回声 第 3 集.srt"),  // l10n-ignore
                            Rules.SubtitleChoice(id: "/fixture/雾港的回声/雾港的回声 第 3 集.zh-Hant.srt", name: "雾港的回声 第 3 集.zh-Hant.srt")]  // l10n-ignore
    static let audio = [Rules.AudioChoice(id: 0, title: "日语 · AAC 2.0"), Rules.AudioChoice(id: 1, title: "国语 · AAC 2.0")]  // l10n-ignore

    static let summary = Rules.PreviewSummary(
        offsetSeconds: 1.4, correlation: 0.62, supportingRegions: 3,
        examples: [Rules.Example(text: "你听见雾笛了吗", oldStart: 131.3, newStart: 132.7),  // l10n-ignore
                   Rules.Example(text: "灯塔今晚会亮到天明", oldStart: 1300.0, newStart: 1301.4),  // l10n-ignore
                   Rules.Example(text: "我们明天在港口见", oldStart: 2585.8, newStart: 2587.2)])  // l10n-ignore
    static let alignedSummary = Rules.PreviewSummary(offsetSeconds: 0.02, correlation: 0.71, supportingRegions: 3, examples: summary.examples.map {
        Rules.Example(text: $0.text, oldStart: $0.oldStart, newStart: $0.oldStart + 0.02)
    })

    static func data(video: String? = video, subtitles: [Rules.SubtitleChoice]? = nil, selected: Bool = true, audio: [Rules.AudioChoice]? = nil,
                     phase: Rules.Phase = .idle, notice: String? = nil, canAudition: Bool = true, cancelled: Bool = false,
                     savedFrom: Rules.PreviewSummary? = nil) -> LocalSubtitleSyncData {
        let list = subtitles ?? Self.subtitles
        var data = LocalSubtitleSyncData(video: video, subtitles: list, selectedSubtitle: selected ? list.first?.id : nil,
                                         audioTracks: audio ?? Self.audio, selectedAudio: 0, phase: phase, notice: notice,
                                         canAudition: canAudition, cancelled: cancelled)
        data.savedFrom = savedFrom
        return data
    }

    static let noMedia = data(video: nil, subtitles: [], selected: false, audio: [])
    static let noSubtitle = data(subtitles: [], selected: false)
}

// MARK: - Live

/// The analysis of the kernel as the window uses it: the numbers to show and the call that writes the new file. The kernel's own value
/// (its `Preview`) stays inside the closure.
struct LocalSubtitleSyncAnalysis: Sendable {
    let summary: LocalSubtitleSyncRules.PreviewSummary
    let confirm: @Sendable (URL) throws -> Void
}

/// Holds the window's state, the analysis task and the player calls. This is the only place that touches the session.
@MainActor
final class LocalSubtitleSyncController: ObservableObject {
    typealias Rules = LocalSubtitleSyncRules
    @Published private(set) var data: LocalSubtitleSyncData
    private weak var session: FlayerSession?
    /// The video the window is about (nil when no local video plays) and the video the held analysis is of.
    private(set) var target: LocalMediaTarget?
    private var analysedTarget: LocalMediaTarget?
    private var analysis: LocalSubtitleSyncAnalysis?
    private var savedURL: URL?
    private var task: Task<Void, Never>?
    private var longTask: Task<Void, Never>?
    private var listTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var keyObserver: NSObjectProtocol?
    /// Tells the run that is going from one that was stopped: a stopped run changes nothing when it ends.
    private var runID = UUID()

    // Seams for tests; the defaults talk to the player, the file system and the panels.
    var currentTarget: () -> LocalMediaTarget? = { nil }
    var audioTracks: () -> [FlayerTrack] = { [] }
    /// The file names of a folder (read off the main actor).
    var listFolder: (URL) async -> [String] = { folder in
        await Task.detached {
            let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
            return urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }.map(\.lastPathComponent)
        }.value
    }
    var analyze: (URL, URL, Int) async throws -> LocalSubtitleSyncAnalysis = { media, srt, ordinal in
        let preview = try await LocalSubtitleSync.preview(media: media, srt: srt, audioOrdinal: ordinal)
        let summary = Rules.PreviewSummary(offsetSeconds: preview.offsetSeconds, correlation: preview.correlation,
                                           supportingRegions: preview.supportingRegions,
                                           examples: preview.examples.map { Rules.Example(text: $0.text, oldStart: $0.oldStart, newStart: $0.newStart) })
        return LocalSubtitleSyncAnalysis(summary: summary, confirm: { try LocalSubtitleSync.confirm(preview, to: $0) })
    }
    /// Asks for a file name to save to (a save panel on the window); calls back with nil when the person cancels.
    var askSaveLocation: (_ suggestedName: String, _ folder: URL?, _ done: @escaping (URL?) -> Void) -> Void = { _, _, done in done(nil) }
    /// Asks for another .srt file (an open panel on the window).
    var askSubtitleFile: (_ folder: URL?, _ done: @escaping (URL?) -> Void) -> Void = { _, done in done(nil) }
    var addTrack: (URL, UInt64) async throws -> Void = { _, _ in }
    var playAt: (Double) -> Void = { _ in }
    var showOSD: (String) -> Void = { _ in }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }

    init(session: FlayerSession?) {
        self.session = session
        data = LocalSubtitleSyncData(video: nil)
        if let session {
            currentTarget = { [weak session] in session.flatMap { LocalMediaTarget.current($0) } }
            audioTracks = { [weak session] in session?.model.tracks ?? [] }
            addTrack = { [weak session] url, generation in
                guard let session else { return }
                _ = try await session.controller.addExternalTrack(url, kind: .subtitle, expectedGeneration: generation)
            }
            playAt = { [weak session] seconds in
                session?.controller.seek(.absolute(seconds))
                session?.controller.play()
            }
            showOSD = { [weak session] text in session?.ui.showOSD(text, symbol: "captions.bubble") }
            askSaveLocation = { [weak self] name, folder, done in self?.runSavePanel(name, folder, done) ?? done(nil) }
            askSubtitleFile = { [weak self] folder, done in self?.runOpenPanel(folder, done) ?? done(nil) }
        }
        refreshTarget()
    }

    // MARK: Watching the player

    /// Starts looking at the player: once a second and whenever the window becomes the key window.
    func startWatching(window: NSWindow) {
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTarget() }
        }
        watchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                refreshTarget()
            }
        }
    }

    func stopWatching() {
        watchTask?.cancel(); watchTask = nil
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
    }

    /// Compares the video that plays with the one the window is about (only the generation and the file, nothing is read).
    func refreshTarget() {
        let now = currentTarget()
        if now == target {
            let audible = now != nil && now == analysedTarget
            if data.canAudition != audible { data.canAudition = audible }
            return
        }
        // Reopening the same local file during save/load (e.g. AVFoundation switching to mpv in addTrack)
        // advances generation without changing the video; absorb the new generation instead of cancelling.
        if data.isSaving, let now, let current = target,
           now.url.standardizedFileURL == current.url.standardizedFileURL {
            target = now
            if let analysed = analysedTarget, analysed.url.standardizedFileURL == now.url.standardizedFileURL {
                analysedTarget = now
            }
            data.canAudition = now == analysedTarget
            return
        }
        let hadWork: Bool
        switch data.phase {
        case .analyzing, .result: hadWork = true
        default: hadWork = false
        }
        stopWork()
        target = now
        analysedTarget = nil
        analysis = nil; savedURL = nil
        data.phase = .idle; data.cancelled = false; data.canAudition = false; data.isSaving = false; data.savedFrom = nil
        data.notice = hadWork && now != nil ? FL("正在播放的视频已更换，上次的分析结果已清除。") : nil
        loadVideo(now)
    }

    private func loadVideo(_ media: LocalMediaTarget?) {
        listTask?.cancel()
        guard let media else {
            data.video = nil; data.subtitles = []; data.selectedSubtitle = nil; data.audioTracks = []; data.selectedAudio = 0
            data.loadingSubtitles = false
            return
        }
        data.video = media.url.lastPathComponent
        data.subtitles = []; data.selectedSubtitle = nil
        data.audioTracks = Rules.audioChoices(audioTracks()); data.selectedAudio = 0
        data.loadingSubtitles = true
        let folder = media.url.deletingLastPathComponent()
        listTask = Task { @MainActor in
            let names = await listFolder(folder)
            guard !Task.isCancelled, target == media else { return }
            let chosen = Rules.subtitleChoices(near: media.url, in: names)
            data.subtitles = chosen.map { Rules.SubtitleChoice(id: folder.appendingPathComponent($0).path, name: $0) }
            data.selectedSubtitle = Rules.preselected(chosen, video: media.url).map { folder.appendingPathComponent($0).path }
            data.loadingSubtitles = false
        }
    }

    /// Waits until the folder listing of the shown video is done (the tests).
    func loaded() async { await listTask?.value }

    /// Waits for the analysis that is going (the tests).
    func finished() async { await task?.value }

    /// Waits for the loading of a saved file into the player (the tests).
    func loadFinished() async { await loadTask?.value }

    // MARK: Actions

    func chooseSubtitle(_ id: Rules.SubtitleChoice.ID) {
        guard !data.isAnalyzing, data.subtitles.contains(where: { $0.id == id }) else { return }
        data.selectedSubtitle = id; data.cancelled = false
        if case .failed = data.phase { data.phase = .idle }
    }

    func chooseOtherFile() {
        guard !data.isAnalyzing else { return }
        let folder = target?.url.deletingLastPathComponent()
        askSubtitleFile(folder) { [weak self] url in
            guard let self, let url else { return }
            let choice = Rules.SubtitleChoice(id: url.standardizedFileURL.path, name: url.lastPathComponent)
            data.subtitles.removeAll { $0.id == choice.id }
            data.subtitles.insert(choice, at: 0)
            chooseSubtitle(choice.id)
        }
    }

    func chooseAudio(_ ordinal: Int) {
        guard !data.isAnalyzing, data.audioTracks.contains(where: { $0.id == ordinal }) else { return }
        data.selectedAudio = ordinal; data.cancelled = false
    }

    func start() {
        guard Rules.canStart(data).enabled, let target, let selected = data.selectedSubtitle else { return }
        let srt = URL(fileURLWithPath: selected), ordinal = data.selectedAudio
        data.phase = .analyzing(long: false); data.cancelled = false; data.notice = nil; data.savedFrom = nil
        analysis = nil; analysedTarget = nil; data.canAudition = false
        let id = UUID()
        runID = id
        longTask?.cancel()
        longTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, runID == id else { return }
            markLong()
        }
        task = Task { @MainActor in
            do {
                let result = try await analyze(target.url, srt, ordinal)
                guard runID == id else { return }
                analysis = result; analysedTarget = target
                data.phase = .result(result.summary)
                data.canAudition = currentTarget() == target
                AccessibilityNotification.Announcement(Rules.announcement(result.summary)).post()
                FlayerUtilityWindows.growToFit(id: LocalSubtitleSyncPanel.windowID) { LocalSubtitleSyncPanelLive(controller: self) }
            } catch {
                guard runID == id else { return }
                if error is CancellationError {
                    data.phase = .idle; data.cancelled = true
                } else {
                    let copy = Rules.errorCopy(error, stage: .preview)
                    data.phase = .failed(copy)
                    AccessibilityNotification.Announcement(copy.title).post()
                }
            }
            if runID == id { longTask?.cancel(); task = nil }
        }
    }

    /// Sets the long-running wording (after 30 seconds of analysis).
    func markLong() {
        if case .analyzing = data.phase { data.phase = .analyzing(long: true) }
    }

    /// Stops an analysis or track load that is going (the button, Esc or the window closing); a run that ends later changes nothing.
    func cancel() {
        listTask?.cancel()
        let wasAnalyzing = data.isAnalyzing
        let wasSaving = data.isSaving
        if wasAnalyzing || wasSaving {
            stopWork()
            data.isSaving = false
        }
        guard wasAnalyzing else { return }
        data.phase = .idle; data.cancelled = true
    }

    private func stopWork() {
        runID = UUID()
        task?.cancel(); task = nil
        longTask?.cancel(); longTask = nil
        loadTask?.cancel(); loadTask = nil
    }

    /// Plays the new time of an example, one second early.
    func audition(_ index: Int) {
        guard case .result(let summary) = data.phase, summary.examples.indices.contains(index), currentTarget() == analysedTarget, analysedTarget != nil else {
            data.canAudition = false
            return
        }
        playAt(max(0, summary.examples[index].newStart - 1))
    }

    func saveAs() { save(load: false) }

    func saveAndLoad() { save(load: true) }

    private func save(load: Bool) {
        guard case .result(let summary) = data.phase, !summary.isAligned, !data.isSaving, let analysis, let selected = data.selectedSubtitle else { return }
        let original = URL(fileURLWithPath: selected)
        askSaveLocation(Rules.defaultSaveName(for: original), original.deletingLastPathComponent()) { [weak self] url in
            guard let self, let url else { return }
            write(url, load: load, analysis: analysis, summary: summary)
        }
    }

    /// Writes the shifted file to `url` and, when asked, loads it into the player.
    func write(_ url: URL, load: Bool, analysis: LocalSubtitleSyncAnalysis, summary: Rules.PreviewSummary) {
        data.isSaving = true; data.notice = nil
        do {
            try analysis.confirm(url)
        } catch {
            data.isSaving = false
            let copy = Rules.errorCopy(error, stage: .save)
            data.notice = copy.title + "\n" + copy.message
            AccessibilityNotification.Announcement(copy.title).post()
            return
        }
        savedURL = url
        let name = url.lastPathComponent
        guard load else { finishSave(name, .savedOnly, summary); return }
        guard let analysed = analysedTarget, currentTarget() == analysed else { finishSave(name, .notLoaded, summary); return }
        let loadID = runID
        loadTask?.cancel()
        loadTask = Task { @MainActor in
            do {
                try await addTrack(url, analysed.generation)
                guard !Task.isCancelled, runID == loadID,
                      analysedTarget?.url.standardizedFileURL == analysed.url.standardizedFileURL else { return }
                if let now = currentTarget() {
                    if now.url.standardizedFileURL == analysed.url.standardizedFileURL {
                        target = now
                        analysedTarget = now
                    } else {
                        refreshTarget()
                        return
                    }
                }
                showOSD(FL("已载入对齐后的字幕"))
                finishSave(name, .loaded, summary)
            } catch {
                guard !Task.isCancelled, runID == loadID,
                      analysedTarget?.url.standardizedFileURL == analysed.url.standardizedFileURL else { return }
                if let now = currentTarget() {
                    if now.url.standardizedFileURL == analysed.url.standardizedFileURL {
                        target = now
                        analysedTarget = now
                    } else {
                        refreshTarget()
                        return
                    }
                }
                finishSave(name, .loadFailed(error.localizedDescription), summary)
            }
        }
    }

    private func finishSave(_ name: String, _ outcome: Rules.SavedSummary.Outcome, _ summary: Rules.PreviewSummary) {
        data.isSaving = false
        data.savedFrom = summary
        data.phase = .saved(Rules.SavedSummary(fileName: name, outcome: outcome))
    }

    func revealSaved() { if let savedURL { reveal(savedURL) } }

    /// Back to the first screen with the chosen files kept.
    func reset() {
        guard !data.isAnalyzing else { return }
        stopWork()
        data.isSaving = false
        analysis = nil; analysedTarget = nil; savedURL = nil
        data.phase = .idle; data.cancelled = false; data.canAudition = false; data.savedFrom = nil; data.notice = nil
    }

    func dismissNotice() {
        data.notice = nil
        if case .failed = data.phase { data.phase = .idle }
    }

    var actions: LocalSubtitleSyncActions {
        LocalSubtitleSyncActions(chooseSubtitle: { [weak self] in self?.chooseSubtitle($0) }, chooseOtherFile: { [weak self] in self?.chooseOtherFile() },
                                 chooseAudio: { [weak self] in self?.chooseAudio($0) }, start: { [weak self] in self?.start() },
                                 cancel: { [weak self] in self?.cancel() }, audition: { [weak self] in self?.audition($0) },
                                 saveAs: { [weak self] in self?.saveAs() }, saveAndLoad: { [weak self] in self?.saveAndLoad() },
                                 reveal: { [weak self] in self?.revealSaved() }, reset: { [weak self] in self?.reset() },
                                 dismissNotice: { [weak self] in self?.dismissNotice() })
    }

    // MARK: Panels

    private func runSavePanel(_ name: String, _ folder: URL?, _ done: @escaping (URL?) -> Void) {
        guard let window = FlayerUtilityWindows.window(id: LocalSubtitleSyncPanel.windowID) else { done(nil); return }
        let panel = NSSavePanel()
        if let type = UTType(filenameExtension: "srt") { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = name
        panel.directoryURL = folder
        panel.canCreateDirectories = true
        panel.attachInSystemAppearance {
            panel.beginSheetModal(for: window) { response in done(response == .OK ? panel.url : nil) }
        }
    }

    private func runOpenPanel(_ folder: URL?, _ done: @escaping (URL?) -> Void) {
        guard let window = FlayerUtilityWindows.window(id: LocalSubtitleSyncPanel.windowID) else { done(nil); return }
        let panel = NSOpenPanel()
        if let type = UTType(filenameExtension: "srt") { panel.allowedContentTypes = [type] }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = folder
        panel.attachInSystemAppearance {
            panel.beginSheetModal(for: window) { response in done(response == .OK ? panel.url : nil) }
        }
    }
}

/// The window's content: the view on the controller's state.
struct LocalSubtitleSyncPanelLive: View {
    @ObservedObject var controller: LocalSubtitleSyncController

    var body: some View {
        LocalSubtitleSyncView(data: controller.data, actions: controller.actions)
            .onDisappear { controller.cancel() }
    }
}
