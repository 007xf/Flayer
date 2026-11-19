import SwiftUI

/// The step list of the one-click job: one row per step with its state, and the progress of the step that is running.
/// Drawn from the pure `TranscriptionPipelineState`; it decides nothing.
struct TranscriptionStepList: View {
    let state: TranscriptionPipelineState

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            ForEach(Array(state.visibleSteps.enumerated()), id: \.element) { index, step in
                row(step, number: index + 1, status: state.steps[step] ?? .waiting)
            }
            if let fraction = Self.runningFraction(state) {
                FlayerProgressBar(fraction: fraction)
            }
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .contain)
    }

    /// The fraction of the step that is running; nil when none is (or its fraction is not known).
    static func runningFraction(_ state: TranscriptionPipelineState) -> Double? {
        for step in state.visibleSteps {
            if case .running(let value?) = state.steps[step] ?? .waiting { return value }
        }
        return nil
    }

    static func name(_ step: TranscriptionStep) -> String {
        switch step {
        case .extractAudio: return FL("提取音频")
        case .transcribe: return FL("转写")
        case .translate: return FL("翻译")
        }
    }

    static func statusText(_ status: TranscriptionStepStatus) -> String {
        switch status {
        case .waiting: return FL("等待")
        case .running(let value): return value.map { FlayerL10n.percent($0) } ?? ""
        case .done(let count): return count.map { FL("\($0) 句") } ?? FL("完成")
        case .failed: return FL("失败")
        case .cancelled: return FL("已取消")
        }
    }

    private func row(_ step: TranscriptionStep, number: Int, status: TranscriptionStepStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            marker(number: number, status: status)
            Text(Self.name(step)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: FlayerSpace.sm)
            Text(Self.statusText(status))
                .foregroundStyle(status.isFailure ? AnyShapeStyle(FlayerPalette.warning) : AnyShapeStyle(FlayerPalette.textSecondary)).monospacedDigit()
                .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// The round marker: a check when done, "!" when failed, the step's number otherwise (the accent while it runs).
    private func marker(number: Int, status: TranscriptionStepStatus) -> some View {
        let fill: AnyShapeStyle
        let glyph: String
        switch status {
        case .done: fill = AnyShapeStyle(FlayerPalette.success); glyph = "✓"
        case .running: fill = AnyShapeStyle(FlayerPalette.accent); glyph = "\(number)"
        case .failed: fill = AnyShapeStyle(FlayerPalette.warning); glyph = "!"
        case .cancelled: fill = AnyShapeStyle(FlayerPalette.textTertiary); glyph = "–"
        case .waiting: fill = AnyShapeStyle(FlayerPalette.quietFill); glyph = "\(number)"
        }
        let onFill: AnyShapeStyle = status == .waiting ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(Color.white)
        return Text(glyph).flayerFont(.micro, emphasized: true).foregroundStyle(onFill)
            .frame(width: 16, height: 16).background(Circle().fill(fill))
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
                                .foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                            SettingsButton(FL("更改…")) { session.onShowSettings?(.translation) }
                        }
                    }
                }
                if let problem {
                    Text(problem).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).fixedSize(horizontal: false, vertical: true)
                }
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

    var body: some View {
        let shown = FlayerKeepTogether.text(message, keeping: fileNames).components(separatedBy: "\n")
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerMetrics.errorGlyph - 2, weight: .semibold))
                    .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                ForEach(Array(shown.enumerated()), id: \.offset) { index, line in
                    Text(line).flayerFont(.cardCaption)
                        .foregroundStyle(failed && index == 0 ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textSecondary))
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, FlayerMetrics.noticePaddingVertical)
        .padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(failed ? AnyShapeStyle(FlayerPalette.warning.opacity(0.10)) : AnyShapeStyle(FlayerPalette.quietFill)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message)
    }
}
