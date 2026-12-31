import SwiftUI

/// The step list of the one-click job: one row per step with its state, and the progress of the step that is running.
/// Drawn from the pure `TranscriptionPipelineState`; it decides nothing.
struct TranscriptionStepList: View {
    let state: TranscriptionPipelineState
    /// A source that is fetched over the network: every stage the job reports is listed (also without a translation) and the first
    /// one is "获取音频" (the audio is read from the network, not from a file).
    var remote = false

    /// The stages shown: those of the run, in order.
    private var stages: [TranscriptionStep] {
        remote ? TranscriptionStep.allCases.filter { state.steps[$0] != nil } : state.visibleSteps
    }

    @Environment(\.transcriptionRunBarGeometry) private var geometryRecorder
    @Environment(\.flayerFamily) private var family

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            ForEach(Array(stages.enumerated()), id: \.element) { index, step in
                row(step, number: index + 1, status: state.steps[step] ?? .waiting)
                    .id(step)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// The fraction of the step that is running; nil when none is (or its fraction is not known).
    static func runningFraction(_ state: TranscriptionPipelineState) -> Double? {
        for step in TranscriptionStep.allCases {
            if case .running(let value?, _) = state.steps[step] { return value }
        }
        return nil
    }

    static func name(_ step: TranscriptionStep, remote: Bool = false) -> String {
        switch step {
        case .extractAudio: return remote ? FL("获取音频") : FL("提取音频")
        case .transcribe: return FL("转写")
        case .translate: return FL("翻译")
        }
    }

    static func statusText(_ status: TranscriptionStepStatus) -> String {
        switch status {
        case .waiting: return FL("等待")
        case .running(let value, let detail): return value.map { FlayerL10n.percent($0) } ?? detail.map { phaseLabel($0.phase) } ?? ""
        case .done(let count): return count.map { FL("\($0) 句") } ?? FL("完成")
        case .failed: return FL("失败")
        case .cancelled: return FL("已取消")
        }
    }

    private func row(_ step: TranscriptionStep, number: Int, status: TranscriptionStepStatus) -> some View {
        let detailParts = Self.detailParts(status, remote: remote)
        let spoken = Self.spokenValue(status, remote: remote)
        let runningFraction: Double? = if case .running(let value?, _) = status { value } else { nil }
        let overLimit = step == .extractAudio ? Self.overLimitText(state.audioProgressDetail) : nil
        let isRunningStep: Bool = if case .running = status { true } else { false }
        let indent = Self.markerSize + FlayerSpace.sm
        let content = VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    marker(number: number, status: status)
                    Text(Self.name(step, remote: remote)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: FlayerSpace.sm)
                    Text(Self.statusText(status))
                        .foregroundStyle(status.isFailure ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary)).monospacedDigit()
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                }
                if let detailParts {
                    // Indented by the marker's width and the row's gap, so that it starts under the step's name.
                    // Fits on one line when it can (unchanged in Chinese); wraps cleanly between ` · ` parts in long languages / large text.
                    TranscriptionDetailLine(parts: detailParts)
                        .padding(.leading, indent)
                }
                if let runningFraction {
                    RoomRunProgressBar(fraction: runningFraction)
                        .accessibilityHidden(true)
                        .padding(.leading, indent)
                        .padding(.top, FlayerSpace.xs)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.name(step, remote: remote))
            .modifier(TranscriptionThrottledValue(value: spoken))
            if let overLimit {
                TranscriptionWarningLine(text: overLimit)
                    .padding(.leading, indent)
                    .padding(.top, FlayerSpace.xs)
            }
        }
        return Group {
            if isRunningStep, let geometryRecorder {
                content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    geometryRecorder.runningStepFrame = frame
                }
            } else {
                content
            }
        }
    }

    static let markerSize: CGFloat = 16

    // MARK: Progress detail of the running step (spec 3.2)

    /// The short phase word the running step shows while it has no percentage.
    static func phaseLabel(_ phase: TranscriptionProgressDetail.Phase) -> String {
        switch phase {
        case .preparing: return FL("准备")
        case .connecting: return FL("连接", context: "phase")
        case .analysing: return FL("分析文件")
        case .downloading: return FL("下载", context: "phase")
        case .decoding: return FL("解码")
        }
    }

    /// The parts of the line under the running step, so `TranscriptionDetailLine` can wrap cleanly between ` · ` parts
    /// when a long language (such as German at large text) does not fit on one line, without truncating the remaining time.
    static func detailParts(_ status: TranscriptionStepStatus, remote: Bool) -> [String]? {
        guard case .running(_, let detail?) = status else { return nil }
        guard remote || detail.phase == .analysing else { return nil }
        let speed = detail.bytesPerSecond.isFinite && detail.bytesPerSecond >= 1 && detail.bytesPerSecond < Double(Int64.max)
            ? FL("\(verbatim: FlayerFileFacts.size(Int64(detail.bytesPerSecond)))/秒") : nil
        let read = detail.bytesReceived > 0 && remote ? FL("已读取 \(verbatim: FlayerFileFacts.size(detail.bytesReceived))") : nil
        let parts: [String]
        switch detail.phase {
        case .preparing: parts = [FL("正在确认文件…")]
        case .connecting: parts = [FL("正在连接服务器…")]
        case .analysing:
            parts = [FL("分析文件"), read, speed].compactMap { $0 }
        case .downloading:
            if let total = detail.totalBytes, total > 0 {
                let remaining = detail.remainingText
                parts = [FL("下载", context: "phase"), "\(FlayerFileFacts.size(detail.bytesReceived)) / \(FlayerFileFacts.size(total))", speed, remaining]
                    .compactMap { $0 }
            } else {
                parts = [FL("下载", context: "phase"), read, speed].compactMap { $0 }
            }
        case .decoding: return nil
        }
        return parts.isEmpty ? nil : parts
    }

    /// The line under the running step: what it does now, with the bytes, the speed and the time left once the back end reports them.
    /// A local file (提取音频) has a line only while it is analysed. nil when there is nothing to say.
    static func detailLine(_ status: TranscriptionStepStatus, remote: Bool) -> String? {
        detailParts(status, remote: remote)?.joined(separator: " · ")
    }

    /// What VoiceOver reads as the value of a step: its status and, for the running step, the detail line ("37%，下载 412 MB / 1.1 GB，…").
    static func spokenValue(_ status: TranscriptionStepStatus, remote: Bool) -> String {
        let detail = detailLine(status, remote: remote)?.components(separatedBy: " · ") ?? []
        let parts = ([statusText(status)] + detail).filter { !$0.isEmpty }
        guard var spoken = parts.first else { return "" }
        for part in parts.dropFirst() { spoken = FL("\(verbatim: spoken)，\(verbatim: part)") }
        return spoken
    }

    /// The warning when getting the audio would take longer than the 3-hour limit at the current speed; nil below the limit.
    static func overLimitText(_ detail: TranscriptionProgressDetail?) -> String? {
        guard let seconds = detail?.estimatedTotalSeconds, seconds.isFinite, seconds > AudioExtractor.absoluteLimit else { return nil }
        let roundedSeconds = min((seconds / 60).rounded(.up) * 60, Double(Int64.max).nextDown)
        let formatted = Duration.seconds(roundedSeconds).formatted(
            .units(allowed: [.hours, .minutes], width: .abbreviated).locale(FlayerL10n.locale)
        )
        let time = formatted.replacingOccurrences(of: #"(\d) "#, with: "$1\u{00A0}", options: .regularExpression)
        return FL("按当前速度约需 \(verbatim: time)，超过 3小时上限，到时识别会停止。")
    }

    /// The round marker: a check when done, "!" when failed, the step's number otherwise (the accent while it runs).
    private func marker(number: Int, status: TranscriptionStepStatus) -> some View {
        let fill: AnyShapeStyle
        let glyph: String
        switch status {
        case .done: fill = AnyShapeStyle(FlayerPalette.success); glyph = "✓"
        case .running: fill = AnyShapeStyle(FlayerPalette.mark); glyph = "\(number)"
        case .failed: fill = AnyShapeStyle(FlayerPalette.warning); glyph = "!"
        case .cancelled: fill = AnyShapeStyle(FlayerPalette.textTertiary); glyph = "–"
        case .waiting: fill = AnyShapeStyle(FlayerPalette.quietFill); glyph = "\(number)"
        }
        // The fills of the room are white or bright, so what stands on them is dark.
        let onFill: AnyShapeStyle = status == .waiting ? AnyShapeStyle(FlayerPalette.textSecondary)
            : family == .room ? AnyShapeStyle(FlayerPalette.onProminent) : AnyShapeStyle(Color.white)
        return Text(glyph).flayerFont(.micro, emphasized: true).foregroundStyle(onFill)
            .frame(width: Self.markerSize, height: Self.markerSize).background(Circle().fill(fill))
            .accessibilityHidden(true)
    }
}

/// The languages the translation can be asked for: the list the translate overlay offers (without "auto").
enum TranscriptionTargetLanguages {
    static var all: [(String, String)] {
        [("zh-Hans", "简体中文"), ("zh-Hant", "繁体中文"), ("en", FL("英语")), ("ja", FL("日语")), ("ko", FL("韩语")),  // l10n-ignore
         ("fr", FL("法语")), ("de", FL("德语")), ("es", FL("西班牙语")), ("ru", FL("俄语")),
         ("pt", FL("葡萄牙语")), ("it", FL("意大利语")), ("th", FL("泰语")), ("vi", FL("越南语"))]
    }

    /// The engine row's value: the engine, and for the OpenAI-compatible one the service chosen in 设置 › 字幕翻译.
    static func engineText(_ engine: FlayerTranslationEngine, summary: String?) -> String {
        switch engine {
        case .apple: return FL("Apple 翻译")
        case .deepLX: return "DeepLX"
        case .openAICompatible:
            let service = summary?.components(separatedBy: " · ").first
            return service.map { FL("OpenAI 兼容接口") + " · " + $0 } ?? FL("OpenAI 兼容接口")
        }
    }
}

/// An inline warning under a control: the triangle with the sentence, so that it is not told apart by its colour alone.
struct TranscriptionWarningLine: View {
    let text: String
    var symbol = "exclamationmark.triangle.fill"

    var body: some View {
        Label {
            Text(text).foregroundStyle(FlayerPalette.warningText).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
        }
        .flayerFont(.cardCaption)
    }
}

/// The section 转写后翻译 of the transcription panel: the switch (off by default), and when it is on the target language, the output
/// and the engine of 设置 › 字幕翻译, read only, with 更改… to open that page.
struct TranscriptionTranslateSection: View {
    let session: FlayerSession
    @Binding var translates: Bool
    @Binding var target: String
    @Binding var mode: FlayerTranslationMode
    let engine: FlayerTranslationEngine
    /// What is missing for the engine (nothing entered in the settings yet); nil when it is ready.
    let problem: String?
    /// The target language is the language of the speech: the back end's sentence, shown before the run starts.
    var languageProblem: String? = nil
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Section(FL("转写后翻译")) {
            Toggle(FL("转写后翻译成…"), isOn: $translates)
            if translates {
                FlayerArrangementGroup {
                    SettingsPickerRow(title: FL("目标语言"), selection: $target, items: TranscriptionTargetLanguages.all)
                    FlayerChoiceRow(label: FL("输出"), selection: $mode,
                                    items: [FlayerSegmentItem(value: FlayerTranslationMode.translatedOnly, title: FL("仅译文")),
                                            FlayerSegmentItem(value: FlayerTranslationMode.bilingual, title: FL("双语"))], control: .system) {
                        Text(FL("输出"))
                    }
                    FlayerAdaptiveRow {
                        Text(FL("翻译引擎"))
                    } control: {
                        HStack(spacing: FlayerSpace.md) {
                            Text(TranscriptionTargetLanguages.engineText(engine, summary: OpenAICompatiblePreferences.summary()))
                                .foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                            SettingsButton(FL("更改…")) { session.onShowSettings?(.translation) }
                        }
                    }
                }
                if let problem { TranscriptionWarningLine(text: problem) }
                if let languageProblem { TranscriptionWarningLine(text: languageProblem) }
            }
        }
    }
}

extension TranscriptionStepStatus {
    var isFailure: Bool { if case .failed = self { return true } else { return false } }
}

/// A file name that is kept whole when a line is set: spaces become no-break spaces and a word joiner sits between its characters, so
/// that it moves to the next line as one piece and is broken inside only when it is wider than a whole line (a name such as
/// "Alpine Trail.ai.auto.zh-Hans.双语.srt" was torn at its space, its hyphen and between the two characters of 双语). For drawing only:
/// the text carries invisible characters, so it is never written to a file or compared.
enum FlayerKeepTogether {
    static func text(_ name: String) -> String {
        var out = ""
        for (index, character) in name.enumerated() {
            if index > 0 { out += "\u{2060}" }
            out.append(character == " " ? "\u{00A0}" : character)
        }
        return out
    }

    /// `message` with every one of `names` replaced by its kept-whole form.
    static func text(_ message: String, keeping names: [String]) -> String {
        names.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(message) { $0.replacingOccurrences(of: $1, with: text($1)) }
    }
}

/// The status of a one-click run, inside the card of the step list and directly under the steps: a failure in the warning colour with the
/// triangle, the line that says what was kept under it in the secondary colour; a finished or cancelled run in the plain notice.
struct TranscriptionRunNotice: View {
    let message: String
    let failed: Bool
    /// The names of the files the message mentions; they are kept whole (`FlayerKeepTogether`).
    var fileNames: [String] = []
    /// The summary of the Whisper run under the file names (spec 3.3); nil when there is none.
    var summary: (parts: [String], warning: Bool)? = nil

    var body: some View {
        let shown = FlayerKeepTogether.text(message, keeping: fileNames).components(separatedBy: "\n")
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerMetrics.errorGlyph - 2, weight: .semibold))
                    .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            } else {
                Image(systemName: "info.circle").font(.flayerGlyph(FlayerMetrics.errorGlyph - 2, weight: .semibold))
                    .foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                ForEach(Array(shown.enumerated()), id: \.offset) { index, line in
                    Text(line).flayerFont(.cardCaption)
                        .foregroundStyle(failed && index == 0 ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textSecondary))
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
                if let summary {
                    TranscriptionSummaryLine(parts: summary.parts, warning: summary.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical)
        .padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        // A notice of the room: no plate, a line at its left that says what kind it is.
        .overlay(alignment: .leading) {
            Rectangle().fill(failed ? AnyShapeStyle(FlayerPalette.warning) : AnyShapeStyle(RoomPalette.noticeRule)).frame(width: RoomMetrics.noticeRule)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(summary.map { message + "\n" + $0.parts.joined(separator: " · ") } ?? message)
    }
}

/// The stored result of the playing video, at the top of the panel: its readable name and date, and the two things to do with it:
/// 使用已有结果 (attach it) and 重新识别 (run again; the new result replaces it). A result that is loaded already says so.
struct TranscriptionStoredSection: View {
    let info: StoredTranscriptInfo
    /// 使用已有结果 is being carried out: the button waits (a second press would attach the file again).
    var isBusy = false
    /// Whether 使用已有结果 is the prominent default (Return) button (yielded to 重试翻译 while retry is offered).
    var allowsDefaultAction = true
    let use: () -> Void
    let redo: () -> Void

    var body: some View {
        Section(FL("已有识别结果")) {
            HStack(alignment: .top, spacing: FlayerSpace.sm) {
                Image(systemName: info.inUse ? "checkmark.circle.fill" : "text.bubble")
                    .foregroundStyle(info.inUse ? AnyShapeStyle(FlayerPalette.success) : AnyShapeStyle(FlayerPalette.mark))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(verbatim: info.name).lineLimit(2).truncationMode(.middle).help(info.name)
                    if let details { Text(details).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary) }
                    Text(info.inUse ? FL("这个视频已经识别过，结果正在使用。") : FL("这个视频已经识别过，可以直接使用。"))
                        .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                if !info.inUse {
                    SettingsButton(FL("使用已有结果"), prominent: allowsDefaultAction, isDefault: allowsDefaultAction, action: use)
                        .disabled(isBusy)
                }
                SettingsButton(FL("重新识别"), action: redo)
            }
        }
    }

    /// "识别于 2026年11月18日 14:30 · 412 句".
    private var details: String? {
        let parts = [info.date.map { FL("识别于 \(FlayerFileFacts.date($0))") }, info.lineCount.map { FL("\($0) 句") }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// One Whisper model of the list: its name and size, where it was found (the back end's wording) and whether it is verified.
struct TranscriptionModelRow: View {
    let model: WhisperAvailableModel
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        FlayerRow(title: model.displayName, subtitle: model.sourceText, isSelected: isSelected, showsCheckmark: true, action: action) {
            // The row draws the check only when it is selected; the others keep its room, so that every size and badge is in one column.
            HStack(spacing: FlayerSpace.control) {
                HStack(spacing: FlayerSpace.sm) {
                    Text(verbatim: model.sizeText).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).monospacedDigit()
                    FlayerBadge(text: model.verificationText, tone: model.verification == .verified ? .success : .warning)
                }
                if !isSelected {
                    Image(systemName: "checkmark").flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold).hidden().accessibilityHidden(true)
                }
            }
        }
        .secondarySubtitle()
        .help(model.url.path)
        .accessibilityLabel("\(model.displayName), \(model.sizeText), \(model.sourceText), \(model.verificationText)")
    }
}

/// VoiceOver's value of a step row, renewed at most every 5 seconds while the step runs, so that the bytes and the speed do not chatter.
/// The first value and a change after a quiet interval go through at once; a later one waits for the rest of the interval.
struct TranscriptionThrottledValue: ViewModifier {
    let value: String
    static let interval: TimeInterval = 5
    @StateObject private var spoken = FlayerLocal("")
    @StateObject private var lastChange = FlayerLocal(Date.distantPast)
    @StateObject private var pending = FlayerLocal<Task<Void, Never>?>(nil)

    func body(content: Content) -> some View {
        content
            .accessibilityValue(spoken.value.isEmpty ? value : spoken.value)
            .onAppear { publish(value) }
            .onChange(of: value) { _, newValue in publish(newValue) }
            .onDisappear { pending.value?.cancel(); pending.value = nil }
    }

    private func publish(_ newValue: String) {
        let wait = Self.delay(since: lastChange.value, now: Date())
        pending.value?.cancel()
        guard wait > 0 else { spoken.value = newValue; lastChange.value = Date(); pending.value = nil; return }
        pending.value = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            spoken.value = newValue; lastChange.value = Date(); pending.value = nil
        }
    }

    /// How long a new value waits before VoiceOver gets it: nothing when the last one is `interval` or more ago.
    static func delay(since last: Date, now: Date) -> TimeInterval {
        max(0, interval - now.timeIntervalSince(last))
    }
}

/// The texts of the transcription panel that the spec words (spec sections 3.1 and 3.3).
enum TranscriptionPanelText {
    /// The note under 识别质量 for each level.
    static func qualityNote(_ quality: TranscriptionQuality) -> String {
        switch quality {
        case .fast: return FL("最快，适合先看个大概；不去掉重复和幻听句子。")
        case .balanced: return FL("推荐。跳过没有人声的片段，去掉重复和常见的幻听句子。")
        case .precise: return FL("更慢、更占内存，减少整段跑偏；建议配 large-v3 或日语专用模型。")
        }
    }

    /// The parts of a finished Whisper run's summary, omitting parts whose number is 0 or unknown. `warning` when voice detection
    /// was asked for and did not run. nil when nothing is to be said.
    static func summaryParts(_ summary: WhisperRunSummary?) -> (parts: [String], warning: Bool)? {
        guard let summary else { return nil }
        var parts: [String] = []
        var warning = false
        if summary.vadRan {
            parts.append(FL("人声检测已启用"))
        } else if summary.vadRequested {
            parts.append(FL("人声检测未生效")); warning = true
        }
        if let segments = summary.speechSegments, segments > 0 { parts.append(FL("检出 \(segments) 段")) }
        if summary.coarseTimingCues > 0 { parts.append(FL("\(summary.coarseTimingCues) 句时间较粗")) }
        if summary.removedCues > 0 { parts.append(FL("已去掉 \(summary.removedCues) 句重复")) }
        return parts.isEmpty ? nil : (parts, warning)
    }

    /// The one-line summary of a finished Whisper run ("人声检测已启用 · 检出 214 段 · 12 句时间较粗 · 已去掉 7 句重复"); a part is left
    /// out when its number is 0 or unknown. `warning` when voice detection was asked for and did not run. nil when nothing is to be said.
    static func summary(_ summary: WhisperRunSummary?) -> (text: String, warning: Bool)? {
        summaryParts(summary).map { ($0.parts.joined(separator: " · "), $0.warning) }
    }
}

/// Running-step detail line: single line when it fits (unchanged in Chinese), else wraps cleanly between ` · ` parts
/// so long languages at large text (such as German `Noch etwa 2 Std., 18 Min.`) are never truncated with `…`.
struct TranscriptionDetailLine: View {
    let parts: [String]

    var body: some View {
        let candidates = TranscriptionSummaryLine.candidateLayouts(for: parts)
        if candidates.count <= 1 {
            Text(candidates.first?.first ?? "").settingsCaption().monospacedDigit().fixedSize(horizontal: false, vertical: true)
        } else {
            ViewThatFits(in: .horizontal) {
                ForEach(Array(candidates.dropLast().enumerated()), id: \.offset) { _, lines in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line).settingsCaption().monospacedDigit().fixedSize(horizontal: true, vertical: true)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        Text(part).settingsCaption().monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// The summary line of a finished run: a caption, the whole line in the text-grade warning colour when voice detection did not run.
/// Fits on one line when it can (keeping Simplified Chinese as a single line); otherwise breaks cleanly between parts so no ` · `
/// separator is left at the end of a wrapped line.
struct TranscriptionSummaryLine: View {
    let parts: [String]
    let warning: Bool

    /// Candidate line groupings tried from most compact to one part per line; ` · ` appears only between parts on the same line.
    static func candidateLayouts(for parts: [String]) -> [[String]] {
        guard !parts.isEmpty else { return [] }
        let joined = parts.joined(separator: " · ")
        if parts.count == 1 { return [[joined]] }
        var layouts: [[String]] = [[joined]]
        if parts.count == 3 {
            layouts.append([parts[0...1].joined(separator: " · "), parts[2]])
            layouts.append([parts[0], parts[1...2].joined(separator: " · ")])
        } else if parts.count >= 4 {
            let split = parts.count - 1
            layouts.append([parts[0..<split].joined(separator: " · "), parts[split...].joined(separator: " · ")])
            let half = parts.count / 2
            layouts.append([parts[0..<half].joined(separator: " · "), parts[half...].joined(separator: " · ")])
        }
        layouts.append(parts)
        return layouts
    }

    var body: some View {
        let candidates = Self.candidateLayouts(for: parts)
        if candidates.count <= 1 {
            lineText(candidates.first?.first ?? "", fixed: false)
        } else {
            ViewThatFits(in: .horizontal) {
                ForEach(Array(candidates.dropLast().enumerated()), id: \.offset) { _, lines in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            lineText(line, fixed: true)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        lineText(part, fixed: false)
                    }
                }
            }
        }
    }

    @ViewBuilder private func lineText(_ line: String, fixed: Bool) -> some View {
        if warning {
            // No glyph of its own: the notice around it has its glyph column, and the line starts under the message above.
            // Not settingsCaption(): it sets the secondary colour on the text itself, and the inner style would win over the warning colour.
            Text(line).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText)
                .fixedSize(horizontal: fixed, vertical: true)
        } else {
            Text(line).settingsCaption().fixedSize(horizontal: fixed, vertical: true)
        }
    }
}

// MARK: - Pinned run bar, run-settings summary, and announcements

/// Opt-in layout recorder used by offscreen render notes (spec section 7) and layout tests (spec section 11).
/// Nil in normal interactive runs so views carry no extra measurement work.
@MainActor
final class TranscriptionRunBarGeometryRecorder {
    var buttonFrames: [String: CGRect] = [:]
    var runningStepFrame: CGRect?
    var statusScrolls = false
    var barFrame: CGRect?
    var bodyHeight: CGFloat?
}

private struct TranscriptionRunBarGeometryKey: EnvironmentKey {
    static let defaultValue: TranscriptionRunBarGeometryRecorder? = nil
}

extension EnvironmentValues {
    var transcriptionRunBarGeometry: TranscriptionRunBarGeometryRecorder? {
        get { self[TranscriptionRunBarGeometryKey.self] }
        set { self[TranscriptionRunBarGeometryKey.self] = newValue }
    }
}

/// One key-value row of the `本次识别` summary shown while a run is active.
struct TranscriptionRunSummaryRow: Equatable {
    let label: String
    let value: String
}

/// Read-only summary of the active run's settings, replacing `识别引擎` and `转写后翻译` while a run is going (spec section 4).
struct TranscriptionRunSettingsSummary: View {
    let rows: [TranscriptionRunSummaryRow]
    let expanded: Bool
    let toggleExpanded: () -> Void

    static func rows(engine: TranscriptionState.Engine, model: URL?, availableModels: [WhisperAvailableModel],
                     quality: TranscriptionQuality, language: String, languageItems: [(String, String)],
                     initialPrompt: String, translates: Bool, targetLanguage: String, mode: FlayerTranslationMode,
                     translationEngine: FlayerTranslationEngine, openAISummary: String?) -> [TranscriptionRunSummaryRow] {
        var result: [TranscriptionRunSummaryRow] = []
        let engineTitle = engine == .whisper ? FL("Whisper.cpp（本机，支持 Metal 加速）") : FL("Apple 语音识别（本机）")
        result.append(.init(label: FL("引擎"), value: engineTitle))
        if engine == .whisper {
            if let modelName = availableModels.first(where: { $0.url == model })?.displayName ?? model?.lastPathComponent,
               !modelName.isEmpty {
                result.append(.init(label: FL("模型"), value: modelName))
            }
            result.append(.init(label: FL("识别质量"), value: quality.label))
        }
        let languageName = languageItems.first(where: { $0.0 == language })?.1 ?? language
        if !languageName.isEmpty {
            result.append(.init(label: FL("语言"), value: languageName))
        }
        let trimmedPrompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            result.append(.init(label: FL("提示词"), value: initialPrompt))
        }
        if translates {
            let targetName = TranscriptionTargetLanguages.all.first(where: { $0.0 == targetLanguage })?.1 ?? targetLanguage
            let modeTitle = mode == .translatedOnly ? FL("仅译文") : FL("双语")
            let engineText = TranscriptionTargetLanguages.engineText(translationEngine, summary: openAISummary)
            result.append(.init(label: FL("翻译"), value: [targetName, modeTitle, engineText].joined(separator: " · ")))
        }
        return result
    }

    var body: some View {
        Section(FL("本次识别")) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                LabeledContent(row.label) {
                    Text(verbatim: row.value)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.value)
                }
            }
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(expanded ? FL("收起全部设置") : FL("显示全部设置"), action: toggleExpanded)
            }
        }
    }
}

/// Pure button descriptor for `TranscriptionRunBar` (spec section 3.3).
struct TranscriptionRunBarButton: Equatable, Identifiable {
    enum Kind: Hashable {
        case start, cancel, cancelling, retryTranslation
    }

    var kind: Kind
    var title: String
    var role: ButtonRole? = nil
    var prominent = false
    var isDefault = false
    var isCancel = false
    var isEnabled = true
    var help = ""
    var accessibilityIdentifier: String

    var id: Kind { kind }
}

/// Pure state-to-UI mapping for `TranscriptionRunBar`: visibility, caption and button roles (spec sections 3.1-3.3).
enum TranscriptionRunBarModel {
    static let primaryIdentifier = "transcription.runBar.primary"
    static let secondaryIdentifier = "transcription.runBar.secondary"
    static let closeIdentifier = "transcription.runBar.close"

    enum StatusKind: Equatable {
        case none, installationNotice, steppedRun, nonSteppedProgress, nonSteppedPreparing, pageStatus
    }

    /// Which status block branch `TranscriptionRunBar` renders. An installation problem always takes precedence over a stale step list
    /// so a disabled Start button never lacks a visible reason.
    static func statusKind(installationProblem: String?, showsSteps: Bool, run: TranscriptionPipelineState?,
                           isRunning: Bool, progress: Double?, pageStatus: String?) -> StatusKind {
        if installationProblem != nil { return .installationNotice }
        if showsSteps, run != nil { return .steppedRun }
        if isRunning { return progress != nil ? .nonSteppedProgress : .nonSteppedPreparing }
        if pageStatus != nil { return .pageStatus }
        return .none
    }

    /// Whether the stored-result card's `使用已有结果` button acts as the window's default (Return) action.
    /// Yielded to `重试翻译` whenever the bar offers a retry so at most one default button exists across form and bar.
    static func storedCardHasDefault(stored: StoredTranscriptInfo?, sourceIsReady: Bool, isRunning: Bool,
                                     canRetryTranslation: Bool) -> Bool {
        guard !isRunning, sourceIsReady, let stored, !stored.inUse else { return false }
        return !canRetryTranslation
    }

    static func showsBar(showsStartButton: Bool, isRunning: Bool, run: TranscriptionPipelineState?,
                         pageStatus: String?, installationProblem: String?, canRetryTranslation: Bool) -> Bool {
        showsStartButton || isRunning || run != nil || pageStatus != nil || installationProblem != nil || canRetryTranslation
    }

    static func caption(isRunning: Bool, startBlock: String?, translates: Bool, engineProblem: String?,
                        installationProblem: String?, sourceIsLoading: Bool) -> String? {
        guard !isRunning else { return nil }
        let block = startBlock ?? (translates ? engineProblem : nil)
        if let block, !block.isEmpty {
            // The damaged-installation notice already appears in the bar's status block right above the button.
            if let installationProblem, block == installationProblem { return nil }
            return block
        }
        if sourceIsLoading { return FL("可以现在开始；字幕会在视频载入后自动加载。") }
        return nil
    }

    static func buttons(isRunning: Bool, isCancelling: Bool, showsStartButton: Bool, canRetryTranslation: Bool,
                        run: TranscriptionPipelineState?, noModel: Bool, startBlock: String?, translates: Bool,
                        engineProblem: String?, retryLanguageProblem: String?) -> [TranscriptionRunBarButton] {
        if isRunning {
            if isCancelling {
                return [.init(kind: .cancelling, title: FL("正在取消…"), role: .cancel, prominent: false,
                              isDefault: false, isCancel: false, isEnabled: false,
                              accessibilityIdentifier: primaryIdentifier)]
            }
            return [.init(kind: .cancel, title: FL("取消"), role: .cancel, prominent: false,
                          isDefault: false, isCancel: true, isEnabled: true,
                          accessibilityIdentifier: primaryIdentifier)]
        }

        let startBlocked = startBlock != nil || (translates && engineProblem != nil)
        let finishedOK = run?.outcome == .finished

        if canRetryTranslation {
            let retryBlocked = (translates && engineProblem != nil) || retryLanguageProblem != nil
            let retryHelp = retryLanguageProblem ?? (translates ? (engineProblem ?? "") : "")
            var list: [TranscriptionRunBarButton] = [
                .init(kind: .retryTranslation, title: FL("重试翻译"), prominent: true,
                      isDefault: !retryBlocked, isCancel: false, isEnabled: !retryBlocked,
                      help: retryHelp, accessibilityIdentifier: primaryIdentifier)
            ]
            if showsStartButton {
                list.append(.init(kind: .start, title: FL("开始识别并加载字幕"), prominent: false,
                                  isDefault: false, isCancel: false, isEnabled: !startBlocked,
                                  help: startBlock ?? "", accessibilityIdentifier: secondaryIdentifier))
            }
            return list
        }

        guard showsStartButton else { return [] }
        let startProminent = !noModel && !finishedOK
        let startDefault = startProminent && !startBlocked
        return [.init(kind: .start, title: FL("开始识别并加载字幕"), prominent: startProminent,
                      isDefault: startDefault, isCancel: false, isEnabled: !startBlocked,
                      help: startBlock ?? "", accessibilityIdentifier: primaryIdentifier)]
    }
}

/// Pure VoiceOver announcement generator for transcription pipeline transitions (spec section 6).
enum TranscriptionAnnouncements {
    /// Returns every announcement for a state transition in order: step ends (`%@：%@`), then step starts (`%@：进行中`).
    /// Empty on percent/detail-only updates.
    static func messages(old: TranscriptionPipelineState?, new: TranscriptionPipelineState?, remote: Bool = false) -> [String] {
        guard let new else { return [] }
        var ended: [String] = []
        var started: [String] = []
        for step in TranscriptionStep.allCases {
            guard let newStatus = new.steps[step] else { continue }
            let oldStatus = old?.steps[step]
            if isEnded(newStatus), oldStatus.map(isEnded) != true {
                let stepName = TranscriptionStepList.name(step, remote: remote)
                let word = TranscriptionStepList.statusText(newStatus)
                ended.append(FL("\(verbatim: stepName)：\(verbatim: word)"))
            } else if isRunning(newStatus), oldStatus.map(isRunning) != true {
                let stepName = TranscriptionStepList.name(step, remote: remote)
                started.append(FL("\(verbatim: stepName)：进行中"))
            }
        }
        return ended + started
    }

    /// Announces when a step finishes (`%@：%@`) and/or starts running (`%@：进行中`); nil on percent/detail-only updates.
    static func text(old: TranscriptionPipelineState?, new: TranscriptionPipelineState?, remote: Bool = false) -> String? {
        join(messages(old: old, new: new, remote: remote))
    }

    /// First line of the closing notice when a run transitions to finished/failed/cancelled.
    static func runEndNoticeText(old: TranscriptionPipelineState?, new: TranscriptionPipelineState?, message: String?) -> String? {
        guard old?.isFinished != true, new?.isFinished == true, let message else { return nil }
        let line = message.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return line?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One combined announcement for a pipeline state transition (step end -> step start -> run-end notice)
    /// so back-to-back VoiceOver posts never interrupt each other.
    static func combinedAnnouncement(old: TranscriptionPipelineState?, new: TranscriptionPipelineState?,
                                     remote: Bool = false, message: String?) -> String? {
        var parts = messages(old: old, new: new, remote: remote)
        if let notice = runEndNoticeText(old: old, new: new, message: message) {
            parts.append(notice)
        }
        return join(parts)
    }

    /// Announcement when cancel is requested.
    static func cancellingText(wasCancelling: Bool, isCancelling: Bool) -> String? {
        !wasCancelling && isCancelling ? FL("正在取消…") : nil
    }

    private static func join(_ parts: [String]) -> String? {
        guard var combined = parts.first else { return nil }
        for part in parts.dropFirst() {
            combined = FL("\(verbatim: combined)，\(verbatim: part)")
        }
        return combined
    }

    private static func isRunning(_ status: TranscriptionStepStatus) -> Bool {
        if case .running = status { return true }
        return false
    }

    private static func isEnded(_ status: TranscriptionStepStatus) -> Bool {
        switch status {
        case .done, .failed, .cancelled: return true
        case .waiting, .running: return false
        }
    }
}

/// Pinned bottom bar of the AI transcription panel: holds the status block (step list, progress, warnings, notice)
/// and the action row (optional caption + buttons) outside the scrolling form (spec section 3).
struct TranscriptionRunBar: View {
    let run: TranscriptionPipelineState?
    let showsSteps: Bool
    let remoteSource: Bool
    let isRunning: Bool
    let progress: Double?
    let reportsInCard: Bool
    let message: String?
    let runSummary: (parts: [String], warning: Bool)?
    let pageStatus: String?
    let installationProblem: String?
    let caption: String?
    let buttons: [TranscriptionRunBarButton]
    let focusedButton: FocusState<TranscriptionRunBarButton.Kind?>.Binding
    let onAction: (TranscriptionRunBarButton.Kind) -> Void
    /// Closes the window; nil where there is no window to close.
    var close: (() -> Void)? = nil

    @Environment(\.utilityPanelBodyHeight) private var bodyHeight
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.transcriptionRunBarGeometry) private var geometryRecorder
    @StateObject private var actionRowHeight = FlayerLocal<CGFloat>(0)
    @StateObject private var statusNaturalHeight = FlayerLocal<CGFloat>(0)

    private static let noticeScrollID = "transcription.runBar.notice"

    private var statusKind: TranscriptionRunBarModel.StatusKind {
        TranscriptionRunBarModel.statusKind(
            installationProblem: installationProblem, showsSteps: showsSteps, run: run,
            isRunning: isRunning, progress: progress, pageStatus: pageStatus
        )
    }

    private var hasStatusBlock: Bool { statusKind != .none }

    private var hasActionRow: Bool { caption != nil || !buttons.isEmpty }

    /// Maximum height of the status block when the window height is constrained (bar <= 50 % of page height below title).
    private var statusMaxHeight: CGFloat? {
        guard let bodyHeight else { return nil }
        let barCap = bodyHeight * 0.5
        let actionPart = hasActionRow ? (max(actionRowHeight.value, FlayerMetrics.capsuleHeight) + FlayerSpace.md) : 0
        let chrome = RoomMetrics.toolFooterGap + RoomMetrics.toolFooterBottom + actionPart
        return max(barCap - chrome, 44)
    }

    /// Scroll anchor inside a capped status block: the running step, else the closing notice when a run ended, else the failed step.
    private var scrollTargetID: AnyHashable? {
        guard statusKind == .steppedRun, let run else { return nil }
        for step in TranscriptionStep.allCases {
            if case .running = run.steps[step] { return AnyHashable(step) }
        }
        if reportsInCard, message != nil { return AnyHashable(Self.noticeScrollID) }
        if let failed = run.failedStep { return AnyHashable(failed) }
        return nil
    }

    /// Running steps anchor to `.top` so marker, name and percent stay visible even when a wrapped warning exceeds the cap;
    /// closing notices and failed steps anchor to `.bottom`.
    private var scrollTargetAnchor: UnitPoint {
        guard let target = scrollTargetID else { return .top }
        if target == AnyHashable(Self.noticeScrollID) || run?.failedStep.map(AnyHashable.init) == target {
            return .bottom
        }
        return .top
    }

    private var statusAnimationKey: String {
        "\(statusKind)-\(reportsInCard)-\(message != nil)-\(TranscriptionStepList.overLimitText(run?.audioProgressDetail) != nil)"
    }

    var body: some View {
        let bar = VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                if hasStatusBlock {
                    statusContainer
                        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: statusAnimationKey)
                }
                if hasActionRow {
                    actionRow
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if abs(actionRowHeight.value - height) > 0.5 { actionRowHeight.value = height }
                        }
                }
            }
            .padding(.horizontal, RoomMetrics.toolInset)
            .padding(.top, RoomMetrics.toolFooterGap)
            .padding(.bottom, RoomMetrics.toolFooterBottom)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FL("识别进度"))
        .onChange(of: hasStatusBlock) { _, visible in
            if !visible { statusNaturalHeight.value = 0 }
        }

        if let geometryRecorder {
            bar
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    geometryRecorder.barFrame = frame
                }
                .onChange(of: bodyHeight, initial: true) { _, height in
                    geometryRecorder.bodyHeight = height
                }
        } else {
            bar
        }
    }

    private var statusNeedsScroll: Bool {
        guard let cap = statusMaxHeight, statusNaturalHeight.value > 0 else { return false }
        return statusNaturalHeight.value > cap + 0.5
    }

    @ViewBuilder private var statusContainer: some View {
        Group {
            if let cap = statusMaxHeight, statusNeedsScroll {
                ScrollViewReader { proxy in
                    FlayerScrollView(.vertical, showsIndicators: true) {
                        measuredStatusBlock
                    }
                    .frame(height: cap)
                    .onAppear {
                        if let target = scrollTargetID { proxy.scrollTo(target, anchor: scrollTargetAnchor) }
                    }
                    .onChange(of: scrollTargetID) { _, target in
                        guard let target else { return }
                        if let curve = FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion) {
                            withAnimation(curve) { proxy.scrollTo(target, anchor: scrollTargetAnchor) }
                        } else {
                            proxy.scrollTo(target, anchor: scrollTargetAnchor)
                        }
                    }
                }
            } else {
                measuredStatusBlock
            }
        }
        .onChange(of: statusNeedsScroll, initial: true) { _, scrolling in
            geometryRecorder?.statusScrolls = scrolling
        }
    }

    private var measuredStatusBlock: some View {
        statusBlock
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if abs(statusNaturalHeight.value - height) > 0.5 { statusNaturalHeight.value = height }
            }
    }

    @ViewBuilder private var statusBlock: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            switch statusKind {
            case .installationNotice:
                if let installationProblem { installationNotice(installationProblem) }
            case .steppedRun:
                if let run {
                    TranscriptionStepList(state: run, remote: remoteSource)
                    if reportsInCard, let message {
                        TranscriptionRunNotice(message: message, failed: run.failedStep != nil,
                                               fileNames: [run.transcriptFile, run.translatedFile].compactMap { $0?.lastPathComponent },
                                               summary: runSummary)
                            .id(Self.noticeScrollID)
                    }
                }
            case .nonSteppedProgress:
                if let progress {
                    VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                        Text(FL("正在识别… \(Int(progress * 100))%"))
                            .flayerFont(.cardCaption)
                            .foregroundStyle(FlayerPalette.textSecondary)
                            .monospacedDigit()
                        RoomRunProgressBar(fraction: progress)
                    }
                }
            case .nonSteppedPreparing:
                HStack(spacing: FlayerSpace.sm) {
                    ProgressView().controlSize(.small)
                    Text(FL("正在准备…"))
                        .flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.textSecondary)
                }
                .accessibilityElement(children: .combine)
            case .pageStatus:
                if let pageStatus { FlayerInlineNotice(text: pageStatus) }
            case .none:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Damaged-installation warning inside the bar: warning triangle with text-grade warning colour on the warning wash.
    private func installationNotice(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.flayerGlyph(FlayerMetrics.errorGlyph - 2, weight: .semibold))
                .foregroundStyle(FlayerPalette.warning)
                .accessibilityHidden(true)
            Text(text)
                .flayerFont(.cardCaption)
                .foregroundStyle(FlayerPalette.warningText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical)
        .padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        .overlay(alignment: .leading) { Rectangle().fill(FlayerPalette.warning).frame(width: RoomMetrics.noticeRule) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    @ViewBuilder private var actionRow: some View {
        if let caption {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    captionView(caption)
                    Spacer(minLength: FlayerSpace.md)
                    actionButtons
                }
                VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                    captionView(caption).frame(maxWidth: .infinity, alignment: .leading)
                    actionButtons
                }
            }
        } else {
            actionButtons.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    /// Close and the buttons of the run: side by side, or one above the other when the titles do not fit.
    private var actionButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RoomMetrics.heroActionGap) {
                closeButton
                buttonCluster
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                closeButton
                buttonCluster
            }
        }
    }

    /// 关闭 beside 开始识别 while the window only waits to be told to start.
    @ViewBuilder private var closeButton: some View {
        if let close, !isRunning, buttons.count == 1, buttons[0].kind == .start {
            FlayerPillButton(title: FL("关闭", context: "close"), style: .secondary, action: close)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    geometryRecorder?.buttonFrames[TranscriptionRunBarModel.closeIdentifier] = frame
                }
        }
    }

    private func captionView(_ text: String) -> some View {
        Text(text)
            .settingsCaption()
            .lineLimit(2)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
    }

    @ViewBuilder private var buttonCluster: some View {
        if buttons.count == 2 {
            FlayerAdaptivePair {
                barButton(buttons[0])
            } second: {
                barButton(buttons[1])
            }
            .frame(maxWidth: caption == nil ? .infinity : nil, alignment: .trailing)
        } else if let first = buttons.first {
            barButton(first)
        }
    }

    @ViewBuilder private func barButton(_ descriptor: TranscriptionRunBarButton) -> some View {
        let base = FlayerPillButton(title: descriptor.title, style: SettingsButton.style(role: descriptor.role, prominent: descriptor.prominent),
                                    isEnabled: descriptor.isEnabled, isDefault: descriptor.isDefault, isCancel: descriptor.isCancel) {
            onAction(descriptor.kind)
        }
        .disabled(!descriptor.isEnabled)
        .help(descriptor.help)
        .focused(focusedButton, equals: descriptor.kind)
        .accessibilityIdentifier(descriptor.accessibilityIdentifier)

        if let geometryRecorder {
            base.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                geometryRecorder.buttonFrames[descriptor.accessibilityIdentifier] = frame
            }
        } else {
            base
        }
    }
}
