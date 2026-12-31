import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared form pieces

/// Segmented choice over a list of values, in the shared segmented control; when its titles do not fit in one line at the width the
/// row gives it, the same choices become a full-width pop-up menu (G3, D3). `label` is the accessibility label of the choice;
/// `labelled` says that the bar sits beside a row label (else it spans the form). The bar tells the dialog host what its segments
/// need, so that a dialog which could hold them in one line is widened (up to the wide dialog width) before a pop-up is used.
private func choiceBar<Value: Hashable>(_ label: String, _ selection: Binding<Value>, _ items: [(Value, String)], labelled: Bool = false) -> some View {
    FlayerDialogChoiceBar(label: label, selection: selection, items: items, labelled: labelled)
}

private struct FlayerDialogChoiceBar<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let items: [(Value, String)]
    let labelled: Bool
    @Environment(\.flayerDialogWidthRequest) private var request
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let _ = ask()
        FlayerFittingSegmented(label: label, selection: $selection, items: items.map { FlayerSegmentItem(value: $0.0, title: $0.1) })
    }

    private func ask() {
        guard let request else { return }
        let natural = FlayerFit.segmentedNaturalWidth(titles: items.map(\.1), scale: textScale)
        if labelled { request.askLabelledBar(natural) } else { request.askFullBar(natural) }
    }
}

/// A round icon button used inside list rows of a dialog (move, remove).
private func rowButton(_ symbol: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
    FlayerIconButton(symbol: symbol, label: label, size: FlayerMetrics.rowButton, isEnabled: enabled, action: action)
}

// MARK: - Simple prompts

struct FlayerTextDialog: View {
    let title: String
    let message: String
    var symbol = "character.cursor.ibeam"
    var placeholder = ""
    let initial: String
    var validate: (String) -> String? = { _ in nil }     // returns an error message
    /// What was wrong with the last answer, shown while the field is empty.
    var problem: String?
    let finish: (String?) -> Void
    @StateObject private var text = FlayerLocal("")

    func error(for trimmed: String) -> String? { trimmed.isEmpty ? problem : validate(trimmed) }

    var body: some View {
        let trimmed = text.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = error(for: trimmed)
        FlayerDialogFrame(title: title, symbol: symbol, message: message, canConfirm: !trimmed.isEmpty && error == nil,
                          onCancel: { finish(nil) }, onConfirm: { finish(trimmed) }) {
            FlayerField(placeholder: placeholder, text: $text.value, autofocus: true, isInvalid: error != nil) {
                if !trimmed.isEmpty && error == nil { finish(trimmed) }
            }
            if let error { FlayerFormMessage(text: error) }
        }
        .onAppear { text.value = initial }
    }
}

struct FlayerChoiceDialog: View {
    let title: String
    let message: String?
    var symbol = "list.bullet"
    let options: [String]
    var confirmTitle = FL("应用")
    let finish: (Int?) -> Void
    @StateObject private var selection = FlayerLocal(0)

    var body: some View {
        FlayerDialogFrame(title: title, symbol: symbol, message: message, confirmTitle: confirmTitle,
                          onCancel: { finish(nil) }, onConfirm: { finish(selection.value) }) {
            VStack(spacing: FlayerSpace.xxs) {
                ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                    FlayerRow(title: option, isSelected: selection.value == index, showsCheckmark: true) { selection.value = index }
                }
            }
        }
    }
}

// MARK: - Recording

struct FlayerRecordingDialog: View {
    let purpose: CommandInputPurpose
    let baseName: String
    let finish: (PlaybackRecordingRequest?) -> Void
    @StateObject private var format: FlayerLocal<PlaybackRecordingFormat>
    @StateObject private var destination: FlayerLocal<URL>

    init(purpose: CommandInputPurpose, baseName: String, folder: URL, finish: @escaping (PlaybackRecordingRequest?) -> Void) {
        self.purpose = purpose; self.baseName = baseName; self.finish = finish
        let initial = FlayerRecordingDialog.formats(for: purpose).first ?? .mp4
        _format = StateObject(wrappedValue: FlayerLocal(initial))
        _destination = StateObject(wrappedValue: FlayerLocal(folder.appendingPathComponent(FlayerRecordingDialog.fileName(baseName, initial))))
    }

    static func formats(for purpose: CommandInputPurpose) -> [PlaybackRecordingFormat] {
        switch purpose {
        case .recordAudio: return [.audioM4A, .audioWAV]
        case .recordPackets: return [.nativePackets]
        default: return [.mp4]
        }
    }

    static func fileName(_ base: String, _ format: PlaybackRecordingFormat) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        return "\(base) \(formatter.string(from: Date())).\(format.fileExtension)"
    }

    private func label(_ format: PlaybackRecordingFormat) -> String {
        switch format {
        case .mp4: return FL("MP4 视频（H.264 / AAC，重新编码）")
        case .audioM4A: return FL("M4A 音频（AAC）")
        case .audioWAV: return FL("WAV 音频（无损 PCM）")
        case .nativePackets: return FL("MKV 原始流（不重新编码，画质无损）")
        }
    }

    var body: some View {
        let title = purpose == .recordAudio ? FL("录制音频") : purpose == .recordPackets ? FL("录制原始流") : FL("录制视频")
        FlayerDialogFrame(title: title, symbol: "record.circle", message: FL("从当前位置开始录制，再次选择“停止录制”结束。"), confirmTitle: FL("开始录制"),
                          onCancel: { finish(nil) },
                          onConfirm: { finish(PlaybackRecordingRequest(destination: destination.value, format: format.value)) }) {
            FlayerDialogRow(label: FL("格式")) {
                // With one format only (the packet recording) the value stands on the same plate: a greyed popup beside an
                // enabled row reads as broken.
                FlayerChoiceMenu(label: FL("格式"), selection: Binding(get: { format.value }, set: { value in
                    format.value = value
                    destination.value = destination.value.deletingPathExtension().appendingPathExtension(value.fileExtension)
                }), items: FlayerRecordingDialog.formats(for: purpose).map { ($0, label($0)) })
            }
            FlayerDestinationRow(label: FL("保存为"), url: $destination.value, allowedExtension: format.value.fileExtension)
        }
    }
}

// MARK: - Snapshot

struct FlayerSnapshotDialog: View {
    let renderedDisplay: Bool
    var correctAspect = true
    let finish: (PlaybackSnapshotRequest?) -> Void
    @StateObject private var format = FlayerLocal(PlaybackImageFormat.png)
    @StateObject private var subtitles = FlayerLocal(true)
    @StateObject private var destination: FlayerLocal<URL>

    init(renderedDisplay: Bool, fileName: String, folder: URL, includeSubtitles: Bool, finish: @escaping (PlaybackSnapshotRequest?) -> Void) {
        self.renderedDisplay = renderedDisplay; self.finish = finish
        _destination = StateObject(wrappedValue: FlayerLocal(folder.appendingPathComponent(fileName)))
        _subtitles = StateObject(wrappedValue: FlayerLocal(includeSubtitles))
    }

    var body: some View {
        FlayerDialogFrame(title: renderedDisplay ? FL("保存显示画面") : FL("保存截图"), symbol: "camera",
                          message: renderedDisplay ? FL("按屏幕上看到的效果保存（含缩放、着色器和色彩处理）。") : FL("按视频原始分辨率保存当前帧。"),
                          confirmTitle: FL("保存"), onCancel: { finish(nil) },
                          onConfirm: {
                              finish(PlaybackSnapshotRequest(destination: destination.value, format: format.value,
                                                             includeSubtitles: subtitles.value, renderedDisplay: renderedDisplay, correctAspect: correctAspect))
                          }) {
            FlayerDialogRow(label: FL("格式")) {
                choiceBar(FL("格式"), Binding(get: { format.value }, set: { value in
                    format.value = value
                    destination.value = destination.value.deletingPathExtension().appendingPathExtension(value.rawValue == "jpeg" ? "jpg" : value.rawValue)
                }), PlaybackImageFormat.allCases.map { ($0, $0.rawValue.uppercased()) }, labelled: true)
            }
            FlayerDialogToggleRow(title: FL("包含字幕"), isOn: $subtitles.value)
            FlayerDestinationRow(label: FL("保存为"), url: $destination.value)
        }
    }
}

// MARK: - Frame export

struct FlayerFrameExportDialog: View {
    let duration: Double
    let position: Double
    let finish: (PlaybackFrameExportRequest?) -> Void
    @StateObject private var mode = FlayerLocal(0)          // 0 平均 N 张 · 1 每隔 X 秒 · 2 从当前位置起
    @StateObject private var count = FlayerLocal(16.0)
    @StateObject private var interval = FlayerLocal(10.0)
    @StateObject private var width = FlayerLocal(640.0)
    @StateObject private var format = FlayerLocal(PlaybackImageFormat.jpeg)
    @StateObject private var sheet = FlayerLocal(true)
    @StateObject private var columns = FlayerLocal(4.0)
    @StateObject private var folder: FlayerLocal<URL>

    init(duration: Double, position: Double, folder: URL, finish: @escaping (PlaybackFrameExportRequest?) -> Void) {
        self.duration = duration; self.position = position; self.finish = finish
        _folder = StateObject(wrappedValue: FlayerLocal(folder))
    }

    var times: [Double] {
        guard duration > 0 else { return [] }
        switch mode.value {
        case 1:
            let step = max(interval.value, 0.5)
            return Array(stride(from: step / 2, to: duration, by: step).prefix(500))
        case 2:
            let n = max(Int(count.value), 1)
            let step = max(interval.value, 0.5)
            return (0..<n).map { position + Double($0) * step }.filter { $0 < duration }
        default:
            let n = max(Int(count.value), 1)
            return (0..<n).map { duration * (Double($0) + 0.5) / Double(n) }
        }
    }

    var body: some View {
        let times = times
        FlayerDialogFrame(title: FL("批量导出画面"), symbol: "square.grid.3x3", message: FL("共 \(times.count) 张") + (sheet.value ? FL("，并生成一张缩略图拼图。") : FL("。")),
                          confirmTitle: FL("导出"), canConfirm: !times.isEmpty, onCancel: { finish(nil) },
                          onConfirm: {
                              finish(PlaybackFrameExportRequest(destinationFolder: folder.value, times: times, maxPixelWidth: Int(width.value),
                                                                format: format.value, contactSheetColumns: sheet.value ? Int(columns.value) : nil))
                          }) {
            FlayerDialogRow(label: FL("取帧方式")) {
                choiceBar(FL("取帧方式"), $mode.value, [(0, FL("平均分布")), (1, FL("固定间隔")), (2, FL("从当前位置"))], labelled: true)
            }
            if mode.value != 1 {
                FlayerDialogRow(label: FL("张数")) { Stepper(FL("\(Int(count.value)) 张"), value: $count.value, in: 1...200, step: 1); Spacer() }
            }
            if mode.value != 0 {
                FlayerDialogRow(label: FL("间隔")) { Stepper(FL("\(Int(interval.value)) 秒"), value: $interval.value, in: 1...600, step: 1); Spacer() }
            }
            FlayerDialogRow(label: FL("最大宽度")) {
                choiceBar(FL("最大宽度"), $width.value, [320.0, 640, 1280, 1920, 3840].map { ($0, String(Int($0))) }, labelled: true)
            }
            FlayerDialogRow(label: FL("格式")) {
                choiceBar(FL("格式"), $format.value, PlaybackImageFormat.allCases.map { ($0, $0.rawValue.uppercased()) }, labelled: true)
            }
            FlayerDialogToggleRow(title: FL("生成缩略图拼图"), isOn: $sheet.value)
            if sheet.value {
                FlayerDialogRow(label: FL("拼图列数")) { Stepper(FL("\(Int(columns.value)) 列"), value: $columns.value, in: 2...10); Spacer() }
            }
            FlayerDestinationRow(label: FL("保存到"), url: $folder.value, isFolder: true)
        }
    }
}

// MARK: - Merge timeline

@MainActor
private final class TimelineForm: ObservableObject {
    struct Row: Identifiable { let id = UUID(); var url: URL; var start: Double = 0; var useDuration = false; var duration: Double = 60 }
    @Published var rows: [Row] = []
    @Published var title = FL("合并播放")
}

struct FlayerTimelineDialog: View {
    let finish: (([PlaybackTimelineSegment], String)?) -> Void
    @StateObject private var form = TimelineForm()
    @StateObject private var host = FlayerDialogWindowHolder()

    init(initial: [URL], finish: @escaping (([PlaybackTimelineSegment], String)?) -> Void) {
        self.finish = finish
        let form = TimelineForm()
        form.rows = initial.map { .init(url: $0) }
        _form = StateObject(wrappedValue: form)
    }

    var body: some View {
        FlayerDialogFrame(title: FL("合并为一条时间线"), symbol: "film.stack", message: FL("多个本地文件按顺序连成一条可整体拖动的时间线；可为每段设置入点和长度。"),
                          confirmTitle: FL("合并播放"), canConfirm: !form.rows.isEmpty && !form.title.trimmingCharacters(in: .whitespaces).isEmpty,
                          onCancel: { finish(nil) },
                          onConfirm: {
                              finish((form.rows.map { PlaybackTimelineSegment(source: $0.url, start: $0.start, duration: $0.useDuration ? $0.duration : nil) },
                                      form.title.trimmingCharacters(in: .whitespaces)))
                          }) {
            FlayerDialogRow(label: FL("标题")) { FlayerField(placeholder: FL("标题"), text: $form.title, minHeight: FlayerMetrics.compactFieldHeight) }
            FlayerScrollView {
                VStack(spacing: FlayerSpace.gap) {
                    ForEach(Array(form.rows.enumerated()), id: \.element.id) { index, row in
                        FlayerPanel(padding: FlayerSpace.md) {
                            VStack(alignment: .leading, spacing: FlayerSpace.gap) {
                                HStack(spacing: FlayerSpace.xs) {
                                    Text("\(index + 1). \(row.url.lastPathComponent)").flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                                        .lineLimit(1).truncationMode(.middle)
                                        .flayerFullText(row.url.path)
                                    Spacer()
                                    rowButton("chevron.up", FL("上移"), enabled: index > 0) { move(index, -1) }
                                    rowButton("chevron.down", FL("下移"), enabled: index < form.rows.count - 1) { move(index, 1) }
                                    rowButton("minus.circle", FL("移除")) { form.rows.remove(at: index) }
                                }
                                // In and length: one line where the language lets it, otherwise the length wraps to a second line (G2c).
                                FlayerFlowLayout(spacing: FlayerSpace.sm) {
                                    HStack(spacing: FlayerSpace.sm) {
                                        Text(FL("入点")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize()
                                        FlayerTimeField(title: "0:00:00", seconds: $form.rows[index].start).frame(width: FlayerMetrics.timeFieldWidth)
                                    }
                                    .frame(height: FlayerMetrics.compactFieldHeight)
                                    Toggle(FL("限制长度"), isOn: $form.rows[index].useDuration).toggleStyle(.checkbox).flayerFont(.cardCaption).fixedSize()
                                        .frame(height: FlayerMetrics.compactFieldHeight)
                                    if row.useDuration { FlayerTimeField(title: "0:01:00", seconds: $form.rows[index].duration).frame(width: FlayerMetrics.timeFieldWidth) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .frame(height: FlayerMetrics.dialogListHeight)
            HStack {
                FlayerPillButton(title: FL("添加文件…"), symbol: "plus", style: .secondary, size: .compact) { addFiles() }
                Spacer()
                Text(FL("\(form.rows.count) 段")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            }
            .background(FlayerDialogWindowReader(holder: host))
        }
    }

    private func move(_ index: Int, _ delta: Int) {
        let target = index + delta
        guard form.rows.indices.contains(target) else { return }
        form.rows.swapAt(index, target)
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.movie, .audio]
        FlayerDialog.present(panel, from: host.window) { if $0 == .OK { form.rows += panel.urls.map { .init(url: $0) } } }
    }
}

// MARK: - Subtitle timing

struct FlayerSubtitleTimingDialog: View {
    let finish: ((SubtitleTimingAdjustment, URL, Bool)?) -> Void
    @StateObject private var mode = FlayerLocal(0)          // 0 平移 · 1 帧率 · 2 两点同步
    @StateObject private var offset = FlayerLocal(0.0)
    @StateObject private var offsetText = FlayerLocal("0")
    @StateObject private var sourceFPS = FlayerLocal(25.0)
    @StateObject private var targetFPS = FlayerLocal(23.976)
    @StateObject private var points = FlayerLocal((s1: 60.0, a1: 60.0, s2: 1200.0, a2: 1200.0))
    @StateObject private var load = FlayerLocal(true)
    @StateObject private var destination: FlayerLocal<URL>
    private let rates = [12.0, 15, 23.976, 24, 25, 29.97, 30, 50, 59.94, 60]

    init(destination: URL, finish: @escaping ((SubtitleTimingAdjustment, URL, Bool)?) -> Void) {
        self.finish = finish
        _destination = StateObject(wrappedValue: FlayerLocal(destination))
    }

    /// Whether the offset field (shift and frame-rate modes) holds a number; saving with unparsable text
    /// would otherwise write the last valid offset, which differs from what the field shows.
    private var offsetTextIsValid: Bool {
        mode.value == 2 || Double(offsetText.value.replacingOccurrences(of: ",", with: ".")) != nil
    }

    private var adjustment: SubtitleTimingAdjustment? {
        guard offsetTextIsValid else { return nil }
        switch mode.value {
        case 1: return try? SubtitleTimingAdjustment.frameRate(source: sourceFPS.value, target: targetFPS.value, offset: offset.value)
        case 2:
            let p = points.value
            guard abs(p.s2 - p.s1) > 1 else { return nil }
            let scale = (p.a2 - p.a1) / (p.s2 - p.s1)
            guard scale.isFinite, (0.01...100).contains(scale) else { return nil }
            return SubtitleTimingAdjustment(scale: scale, offset: p.a1 - p.s1 * scale)
        default: return SubtitleTimingAdjustment(scale: 1, offset: offset.value)
        }
    }

    var body: some View {
        let adjustment = adjustment
        FlayerDialogFrame(title: FL("调整字幕时间"), symbol: "timer", message: FL("生成重新定时的字幕文件，样式和特效标签保持不变。"),
                          confirmTitle: FL("保存"), canConfirm: adjustment != nil, onCancel: { finish(nil) },
                          onConfirm: { if let adjustment { finish((adjustment, destination.value, load.value)) } }) {
            choiceBar(FL("调整字幕时间"), $mode.value, [(0, FL("整体平移")), (1, FL("帧率转换")), (2, FL("两点同步"))])
            switch mode.value {
            case 1:
                FlayerDialogRow(label: FL("字幕帧率")) { fpsPicker($sourceFPS.value) }
                FlayerDialogRow(label: FL("视频帧率")) { fpsPicker($targetFPS.value) }
                FlayerDialogRow(label: FL("额外平移")) { offsetField }
            case 2:
                Text(FL("填两句台词：字幕里的时间 → 实际应出现的时间。中间部分按比例拉伸。"))
                    .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                FlayerDialogRow(label: FL("第一句")) {
                    FlayerTimeField(title: FL("字幕时间"), seconds: Binding(get: { points.value.s1 }, set: { points.value.s1 = $0 }))
                    Image(systemName: "arrow.right").foregroundStyle(FlayerPalette.textTertiary)
                    FlayerTimeField(title: FL("实际时间"), seconds: Binding(get: { points.value.a1 }, set: { points.value.a1 = $0 }))
                }
                FlayerDialogRow(label: FL("第二句")) {
                    FlayerTimeField(title: FL("字幕时间"), seconds: Binding(get: { points.value.s2 }, set: { points.value.s2 = $0 }))
                    Image(systemName: "arrow.right").foregroundStyle(FlayerPalette.textTertiary)
                    FlayerTimeField(title: FL("实际时间"), seconds: Binding(get: { points.value.a2 }, set: { points.value.a2 = $0 }))
                }
            default:
                FlayerDialogRow(label: FL("平移")) { offsetField }
            }
            if let adjustment {
                Text(FlayerL10n.decimal(FL("新时间 = 原时间 × %.5f %@ %.3f 秒"), adjustment.scale, adjustment.offset >= 0 ? "+" : "−", abs(adjustment.offset)))
                    .flayerFont(.mono).foregroundStyle(FlayerPalette.textSecondary)
            } else {
                FlayerFormMessage(text: FL("参数无效"))
            }
            FlayerDestinationRow(label: FL("保存为"), url: $destination.value)
            FlayerDialogToggleRow(title: FL("保存后替换当前字幕"), isOn: $load.value)
        }
    }

    private var offsetField: some View {
        HStack(spacing: FlayerSpace.sm) {
            FlayerField(placeholder: FL("秒"), text: Binding(get: { offsetText.value }, set: { value in
                offsetText.value = value
                if let parsed = Double(value.replacingOccurrences(of: ",", with: ".")) { offset.value = parsed }
            }), minHeight: FlayerMetrics.compactFieldHeight, monospacedDigits: true,
                        isInvalid: Double(offsetText.value.replacingOccurrences(of: ",", with: ".")) == nil)
                .frame(width: FlayerMetrics.timeFieldWidth)
            Stepper("", value: Binding(get: { offset.value }, set: { offset.value = $0; offsetText.value = Self.offsetString($0) }), step: 0.1).labelsHidden()
            Text(FL("秒（正数推后）")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            Spacer(minLength: 0)
        }
    }

    private static func offsetString(_ value: Double) -> String {
        let text = String(format: "%.3f", value)
        return text.replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    }

    private func fpsPicker(_ value: Binding<Double>) -> some View {
        FlayerChoiceMenu(label: FL("帧率"), selection: value, items: rates.map { ($0, FlayerL10n.decimal("%g fps", $0)) })
    }
}

// MARK: - Skip ranges (片头 / 片尾 / 跳过区间)

struct FlayerSkipRangesDialog: View {
    let position: Double
    let finish: (PlaybackRangeSettings?) -> Void
    @StateObject private var settings: FlayerLocal<PlaybackRangeSettings>

    init(initial: PlaybackRangeSettings, position: Double, finish: @escaping (PlaybackRangeSettings?) -> Void) {
        self.position = position; self.finish = finish
        _settings = StateObject(wrappedValue: FlayerLocal(initial))
    }

    private var valid: Bool {
        let s = settings.value
        return s.introSeconds >= 0 && s.outroSeconds >= 0 && s.ranges.allSatisfy { $0.end > $0.start && $0.start >= 0 }
    }

    var body: some View {
        FlayerDialogFrame(title: FL("跳略播放"), symbol: "forward.end.alt", message: FL("自动跳过片头、片尾和指定区间；设置按文件夹记忆。"),
                          confirmTitle: FL("保存"), canConfirm: valid, onCancel: { finish(nil) }, onConfirm: { finish(settings.value) }) {
            FlayerDialogToggleRow(title: FL("启用跳略播放"), isOn: $settings.value.enabled)
            FlayerDialogRow(label: FL("片头长度")) { FlayerTimeField(title: "0:00:00", seconds: $settings.value.introSeconds).frame(width: FlayerMetrics.timeFieldWidth); Spacer() }
            FlayerDialogRow(label: FL("片尾长度")) { FlayerTimeField(title: "0:00:00", seconds: $settings.value.outroSeconds).frame(width: FlayerMetrics.timeFieldWidth); Spacer() }
            FlayerSectionHeader(title: FL("跳过区间"))
            ForEach(Array(settings.value.ranges.enumerated()), id: \.element.id) { index, _ in
                HStack(spacing: FlayerSpace.sm) {
                    FlayerTimeField(title: FL("开始"), seconds: $settings.value.ranges[index].start)
                    Image(systemName: "arrow.right").foregroundStyle(FlayerPalette.textTertiary)
                    FlayerTimeField(title: FL("结束"), seconds: $settings.value.ranges[index].end)
                    rowButton("minus.circle", FL("移除")) { settings.value.ranges.remove(at: index) }
                }
            }
            HStack {
                FlayerPillButton(title: FL("添加区间（从当前位置开始）"), symbol: "plus", style: .secondary, size: .compact) {
                    settings.value.ranges.append(PlaybackSkipRange(start: position, end: position + 30))
                }
                Spacer()
            }
        }
    }
}

// MARK: - A-B presets

struct FlayerABPresetsDialog: View {
    let finish: ([PlaybackABPreset]?) -> Void
    @StateObject private var presets: FlayerLocal<[PlaybackABPreset]>

    init(initial: [PlaybackABPreset], finish: @escaping ([PlaybackABPreset]?) -> Void) {
        self.finish = finish
        _presets = StateObject(wrappedValue: FlayerLocal(initial))
    }

    var body: some View {
        let valid = presets.value.allSatisfy { $0.end > $0.start && !$0.title.trimmingCharacters(in: .whitespaces).isEmpty }
        FlayerDialogFrame(title: FL("编辑 A-B 区间"), symbol: "repeat", message: presets.value.isEmpty ? FL("还没有保存的区间。播放时设置 A、B 点后可保存。") : nil,
                          confirmTitle: FL("保存"), canConfirm: valid, onCancel: { finish(nil) }, onConfirm: { finish(presets.value) }) {
            FlayerScrollView {
                VStack(spacing: FlayerSpace.gap) {
                    ForEach(Array(presets.value.enumerated()), id: \.element.id) { index, _ in
                        HStack(spacing: FlayerSpace.sm) {
                            FlayerField(placeholder: FL("名称"), text: $presets.value[index].title, minHeight: FlayerMetrics.compactFieldHeight)
                            FlayerTimeField(title: "A", seconds: $presets.value[index].start).frame(width: FlayerMetrics.timeFieldWidth)
                            FlayerTimeField(title: "B", seconds: $presets.value[index].end).frame(width: FlayerMetrics.timeFieldWidth)
                            rowButton("minus.circle", FL("移除")) { presets.value.remove(at: index) }
                        }
                    }
                }
            }
            .frame(maxHeight: FlayerMetrics.dialogListMaxHeight)
        }
    }
}

// MARK: - Named presets (帧位预置 …)

struct FlayerNamedPresetDialog: View {
    let title: String
    let message: String
    let names: [String]
    let finish: (String?) -> Void
    @StateObject private var name = FlayerLocal("")

    var body: some View {
        let trimmed = name.value.trimmingCharacters(in: .whitespaces)
        FlayerDialogFrame(title: title, symbol: "rectangle.dashed", message: message, confirmTitle: names.contains(trimmed) ? FL("应用") : FL("保存当前"),
                          canConfirm: !trimmed.isEmpty, onCancel: { finish(nil) }, onConfirm: { finish(trimmed) }) {
            if !names.isEmpty {
                VStack(spacing: FlayerSpace.xxs) {
                    ForEach(names, id: \.self) { preset in
                        FlayerRow(title: preset, symbol: "rectangle.dashed", action: { finish(preset) }) {
                            FlayerRowTag(text: FL("应用"))
                        }
                    }
                }
            }
            FlayerField(placeholder: FL("新预置名称"), text: $name.value, autofocus: true, minHeight: FlayerMetrics.compactFieldHeight)
        }
    }
}

// MARK: - Shutdown task (关机设置)

struct FlayerShutdownTaskDialog: View {
    let finish: (FlayerShutdownTask?) -> Void
    @StateObject private var mode = FlayerLocal(FlayerShutdownTask.Mode.at)
    @StateObject private var date = FlayerLocal(Date().addingTimeInterval(3600))
    @StateObject private var minutes: FlayerLocal<Double>
    @StateObject private var action = FlayerLocal(FlayerSystemCommandService.TimedAction.exit)

    init(minutes: Int, finish: @escaping (FlayerShutdownTask?) -> Void) {
        self.finish = finish
        _minutes = StateObject(wrappedValue: FlayerLocal(Double(max(1, minutes))))
    }

    var body: some View {
        FlayerDialogFrame(title: FL("关机设置"), symbol: "power", message: FL("到点或长时间无操作时执行，执行前会有 30 秒可取消的倒计时。"), confirmTitle: FL("设定"),
                          onCancel: { finish(nil) },
                          onConfirm: {
                              var target = date.value
                              if target < Date() { target = Calendar.current.date(byAdding: .day, value: 1, to: target) ?? target }
                              finish(FlayerShutdownTask(mode: mode.value, date: target, minutes: Int(minutes.value), action: action.value))
                          }) {
            choiceBar(FL("关机设置"), $mode.value, [(FlayerShutdownTask.Mode.at, FL("在指定时间")), (.idle, FL("无操作一段时间后")), (.off, FL("取消定时"))])
            if mode.value == .at {
                FlayerDialogRow(label: FL("时间")) { DatePicker("", selection: $date.value, displayedComponents: .hourAndMinute).labelsHidden(); Spacer() }
            } else if mode.value == .idle {
                FlayerDialogRow(label: FL("无操作")) { Stepper(FL("\(Int(minutes.value)) 分钟"), value: $minutes.value, in: 1...600, step: 5); Spacer() }
            }
            if mode.value != .off {
                FlayerDialogRow(label: FL("执行")) {
                    choiceBar(FL("执行"), $action.value, [(FlayerSystemCommandService.TimedAction.exit, FL("退出 Flayer")), (.sleep, FL("睡眠")), (.shutdown, FL("关机"))], labelled: true)
                }
            }
        }
    }
}
