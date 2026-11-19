import AppKit
import CoreText
import SwiftUI

/// The "当前：…" line of the inspector: a quiet panel under a mode row. `text` is what follows the colon; the picture-effect and
/// the audio-effect sections both use it.
struct InspectorStatusLine: View {
    let text: String
    /// `false`: the text is a sentence of its own (the audio section's passthrough and system-engine states) and is shown without "当前：".
    var prefixed = true
    /// `true`: in every language but Simplified Chinese a last line that would hold a single word is balanced (the audio section).
    var balanced = false

    private var shown: String { prefixed ? FL("当前：\(text)") : text }

    var body: some View {
        HStack(alignment: .top, spacing: FlayerSpace.sm) {
            Image(systemName: "info.circle").flayerFont(size: FlayerMetrics.inspectorStatusGlyph).foregroundStyle(FlayerPalette.textTertiary)
            Group {
                if balanced { FlayerBalancedTitle(text: shown, style: .cardCaption, leading: true) }
                else { Text(verbatim: shown).flayerFont(.cardCaption) }
            }
            .foregroundStyle(FlayerPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(FlayerSpace.control)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
    }
}

/// The inspector's 音效 section (audio-ui-design 1): the mode, what is active and why, the output device, the mode's own rows and the
/// loudness reading. It binds to the controller's state and intents (`AudioEffectInspecting`) and composes no sentence of its own.
struct AudioEffectInspectorSection: View {
    let source: (any AudioEffectInspecting)?
    let openAudioSettings: () -> Void
    @StateObject private var adjustingDevice: FlayerLocal<String?>
    @Environment(\.flayerTextScale) private var textScale
    /// Stands for "whichever device is shown" when a surface starts expanded.
    private static let anyDevice = "*"

    init(source: (any AudioEffectInspecting)?, openAudioSettings: @escaping () -> Void) {
        self.source = source
        self.openAudioSettings = openAudioSettings
        _adjustingDevice = StateObject(wrappedValue: FlayerLocal<String?>(source?.startsWithDeviceAdjustment == true ? Self.anyDevice : nil))
    }

    var body: some View {
        let _ = source?.changes.count
        let state = source?.inspectorState ?? .idle
        let rows = AudioEffectInspectorRows(state)
        let settings = state.settings
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            InspectorMenuRow(label: FL("模式", context: "audio effect"), title: settings.mode.title, symbol: "wand.and.stars") {
                ForEach(AudioEffectMode.allCases.filter { $0 != .custom }, id: \.self) { modeButton($0, current: settings.mode) }
                Divider()
                modeButton(.custom, current: settings.mode)
            }
            .disabled(!rows.modeEnabled)
            InspectorStatusLine(text: rows.status, prefixed: rows.statusPrefixed, balanced: true)
            if rows.offersAudioSettings {
                HStack {
                    FlayerPillButton(title: FL("打开音频设置…"), style: .secondary, size: .compact, action: openAudioSettings)
                    Spacer(minLength: 0)
                }
            }
            if let device = state.device {
                AudioDeviceInspectorRow(device: device, isAdjusting: adjustingDevice.value == device.uid || adjustingDevice.value == Self.anyDevice,
                                        toggle: {
                                            let open = adjustingDevice.value == device.uid || adjustingDevice.value == Self.anyDevice
                                            adjustingDevice.value = open ? nil : device.uid
                                        },
                                        source: source)
            }
            if let mode = rows.strengthMode { strengthRow(mode, settings: settings) }
            if rows.showsCustomRows { customRows(state, rows: rows) }
            if rows.showsLoudness { AudioLoudnessReadout(readout: state.loudness) }
        }
    }

    private func modeButton(_ mode: AudioEffectMode, current: AudioEffectMode) -> some View {
        Button { source?.setMode(mode) } label: {
            if mode == current { Label(mode.title, systemImage: "checkmark") } else { Text(mode.title) }
        }
    }

    // MARK: 夜间 / 人声

    private func strengthRow(_ mode: AudioEffectMode, settings: AudioEffectSettings) -> some View {
        let night = mode == .night
        return FlayerChoiceRow(title: FL("强度"), selection: Binding(get: { night ? settings.nightStrength : settings.voiceStrength },
                                                                    set: { night ? source?.setNightStrength($0) : source?.setVoiceStrength($0) }),
                               items: AudioEffectStrength.allCases.map { FlayerSegmentItem(value: $0, title: $0.title) })
            .padding(.vertical, FlayerSpace.xs)
    }

    // MARK: 自定义

    private func levelItems() -> [FlayerSegmentItem<AudioEffectLevel>] {
        AudioEffectLevel.allCases.map { FlayerSegmentItem(value: $0, title: $0.title) }
    }

    /// The label, the choice titles and the widths of the three choice rows of the custom group, in order.
    private static func customChoiceRows() -> [(label: String, titles: [String])] {
        let levels = AudioEffectLevel.allCases.map(\.title)
        return [(FL("夜间"), levels), (FL("人声", context: "audio effect"), levels), (FL("音量标准化"), loudnessChoices.map(Self.loudnessTitle))]
    }

    /// 关 / 轻 / 强 / 精确: the short word for off, like the rows above it (the settings picker keeps 关闭).
    private static func loudnessTitle(_ choice: AudioLoudnessChoice) -> String {
        choice == .off ? FL("关", context: "off, short") : choice.title
    }

    private static let loudnessChoices: [AudioLoudnessChoice] = [.off, .light, .strong, .precise]

    /// The least width a four-choice segmented track has (empty segments with their padding and plate): a pop-up column replacing a
    /// segmented group is never narrower than this (I-S6).
    static func segmentedTrackMinimum(segmentCount: Int = 4, scale: CGFloat = 1) -> CGFloat {
        FlayerFit.segmentedNaturalWidth(titles: Array(repeating: "", count: segmentCount), style: .caption, scale: scale)
    }

    /// The pop-up widths of the custom group when it falls back from segmented controls to pop-ups (I-S6, I1, D3): each row is sized to
    /// the widest option of its OWN row (every case of that row, never the current selection) plus chevron and `FlayerSpace.md`,
    /// never below the segmented track's minimum. Night, Voice and Normalization share one width (the widest of their three), so
    /// those three capsules form one column; Timbre has its own. Width and arrangement do not depend on the selection.
    static func customPopupWidths(textScale: CGFloat) -> (taste: CGFloat, levels: CGFloat) {
        func width(_ titles: [String]) -> CGFloat {
            max(FlayerFit.popupNaturalWidth(titles: titles, scale: textScale) + FlayerSpace.md, segmentedTrackMinimum(scale: textScale))
        }
        let taste = width(AudioTasteEQ.allCases.map(\.title))
        let levels = customChoiceRows().map { width($0.titles) }.max() ?? segmentedTrackMinimum(scale: textScale)
        return (taste, levels)
    }

    /// The one form the choice rows of the custom group share: segmented when every row fits so, a pop-up beside the label (each row at
    /// its own width, `customPopupWidths`) when one does not (a group never mixes the two), stacked when some row's pop-up does not fit
    /// beside its label (the group then stacks them all).
    static func customChoiceStep(textScale: CGFloat) -> FlayerFit.ChoiceStep {
        let body = FlayerFit.nsFont(.body, scale: textScale)
        let popups = customPopupWidths(textScale: textScale)
        let tasteLabel = ceil(FlayerFit.textWidth(FL("音色"), font: body))
        let tasteSegmented = max(FlayerFit.popupNaturalWidth(titles: AudioTasteEQ.allCases.map(\.title), scale: textScale),
                                 segmentedTrackMinimum(scale: textScale))
        var rows: [(label: CGFloat, segmented: CGFloat, popup: CGFloat)] = [
            (label: tasteLabel, segmented: tasteSegmented, popup: popups.taste)
        ]
        rows.append(contentsOf: customChoiceRows().map { row in
            (label: ceil(FlayerFit.textWidth(row.label, font: body)),
             segmented: FlayerFit.segmentedNaturalWidth(titles: row.titles, style: .caption, scale: textScale),
             popup: popups.levels)
        })
        return FlayerFit.uniformChoiceStep(rows: rows, available: InspectorFit.contentWidth(textScale: textScale))
    }

    @ViewBuilder private func customRows(_ state: AudioEffectInspectorState, rows: AudioEffectInspectorRows) -> some View {
        let custom = state.settings.custom
        let loudnessItems: [FlayerSegmentItem<AudioLoudnessChoice>] = Self.loudnessChoices.map {
            FlayerSegmentItem(value: $0, title: Self.loudnessTitle($0), isEnabled: !($0 == .precise && rows.preciseDisabled))
        }
        let popup = Self.customChoiceStep(textScale: textScale) != .segmented
        let popupWidths = Self.customPopupWidths(textScale: textScale)
        FlayerArrangementGroup {
            VStack(alignment: .leading, spacing: 0) {
                if popup {
                    AudioCustomUniformMenuRow(label: FL("音色"), title: custom.taste.title, popupWidth: popupWidths.taste) {
                        tasteMenuItems(current: custom.taste)
                    }
                    AudioCustomUniformChoiceRow(title: FL("夜间"),
                                                selection: Binding(get: { custom.night }, set: { value in source?.editEffect { $0.night = value } }),
                                                items: levelItems(), popupWidth: popupWidths.levels)
                    AudioCustomUniformChoiceRow(title: FL("人声", context: "audio effect"),
                                                selection: Binding(get: { custom.voice }, set: { value in source?.editEffect { $0.voice = value } }),
                                                items: levelItems(), popupWidth: popupWidths.levels)
                    AudioCustomUniformChoiceRow(title: FL("音量标准化"),
                                                selection: Binding(get: { custom.loudness == .automatic ? .off : custom.loudness },
                                                                   set: { value in source?.editEffect { $0.loudness = value } }),
                                                items: loudnessItems, popupWidth: popupWidths.levels)
                } else {
                    InspectorMenuRow(label: FL("音色"), title: custom.taste.title) {
                        tasteMenuItems(current: custom.taste)
                    }
                    FlayerChoiceRow(title: FL("夜间"), selection: Binding(get: { custom.night }, set: { value in source?.editEffect { $0.night = value } }),
                                    items: levelItems()).padding(.vertical, FlayerSpace.xs)
                    FlayerChoiceRow(title: FL("人声", context: "audio effect"), selection: Binding(get: { custom.voice }, set: { value in source?.editEffect { $0.voice = value } }),
                                    items: levelItems()).padding(.vertical, FlayerSpace.xs)
                    FlayerChoiceRow(title: FL("音量标准化"),
                                    selection: Binding(get: { custom.loudness == .automatic ? .off : custom.loudness },
                                                       set: { value in source?.editEffect { $0.loudness = value } }),
                                    items: loudnessItems).padding(.vertical, FlayerSpace.xs)
                }
            }
        }
        if let caption = rows.liveCaption {
            FlayerBalancedTitle(text: caption, style: .caption, leading: true)
                .foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        // While surround cannot run the switch keeps the stored choice and looks disabled (audio-ui-design 1.6: the value applies again when the
        // reason clears). A device whose own surround choice is on file (the memory has one; the interface has no control for it) shows and
        // changes that choice, because the plan follows it.
        FlayerToggleRow(title: FL("耳机环绕"), subtitle: FL("把 5.1 / 7.1 变成耳机里的环绕声"),
                        isOn: Binding(get: { state.device?.surroundOverride ?? custom.surround },
                                      set: { value in
                                          if state.device?.surroundOverride != nil { source?.setDeviceSurround(value) } else { source?.editEffect { $0.surround = value } }
                                      }),
                        balancedCaption: true)
            .disabled(!rows.surroundEnabled)
        if let reason = rows.surroundReason {
            FlayerBalancedTitle(text: reason, style: .caption, leading: true)
                .foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        FlayerToggleRow(title: FL("按设备校正"), subtitle: FL("扬声器和耳机各用一条温和的曲线"),
                        isOn: Binding(get: { custom.deviceCorrection }, set: { value in source?.editEffect { $0.deviceCorrection = value } }),
                        balancedCaption: true)
    }

    @ViewBuilder private func tasteMenuItems(current: AudioTasteEQ) -> some View {
        Button { source?.editEffect { $0.taste = .off } } label: { tasteLabel(.off, current: current) }
        Divider()
        ForEach([AudioTasteEQ.bassBoost, .bright, .warm, .cinema], id: \.self) { taste in
            Button { source?.editEffect { $0.taste = taste } } label: { tasteLabel(taste, current: current) }
        }
    }

    @ViewBuilder private func tasteLabel(_ taste: AudioTasteEQ, current: AudioTasteEQ) -> some View {
        if taste == current { Label(taste.title, systemImage: "checkmark") } else { Text(taste.title) }
    }
}

/// The `音色` menu row when the custom group uses uniform-width pop-ups (I-S6): trailing-aligned at `popupWidth` on the label's row,
/// or full-width below the label when the group stacks.
private struct AudioCustomUniformMenuRow<Items: View>: View {
    let label: String
    let title: String
    let popupWidth: CGFloat
    @ViewBuilder var items: Items
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        FlayerArrangedRow {
            sideBySide
        } narrowest: {
            sideBySide
        } stacked: {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                labelText.fixedSize(horizontal: false, vertical: true)
                InspectorMenu(title: title, fills: true) { items }
            }
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .contain)
    }

    private var labelText: some View {
        Text(label).flayerFont(.body).foregroundStyle(isEnabled ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textDisabled))
    }

    private var sideBySide: some View {
        HStack(alignment: .center, spacing: 0) {
            labelText.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: FlayerSpace.md)
            Menu { items } label: {
                HStack(spacing: FlayerSpace.sm) {
                    Text(title).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                        .foregroundStyle(FlayerPalette.textTertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, FlayerSpace.md)
                .frame(maxWidth: .infinity, minHeight: FlayerFit.segmentedTrackHeight, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.fillSubtle))
                .contentShape(Rectangle())
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
            .frame(width: popupWidth)
            .opacity(isEnabled ? 1 : FlayerDisabledLook.controlOpacity)
            .help(title)
            .accessibilityLabel(label)
            .accessibilityValue(title)
        }
    }
}

/// A choice row of the custom group when the group uses uniform-width pop-ups (I-S6): trailing-aligned at `popupWidth` on the label's
/// row, or full-width below the label when the group stacks.
private struct AudioCustomUniformChoiceRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let items: [FlayerSegmentItem<Value>]
    let popupWidth: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    private var pairs: [(Value, String)] { items.map { ($0.value, $0.title) } }
    private var disabledValues: Set<Value> { Set(items.filter { !$0.isEnabled }.map(\.value)) }

    var body: some View {
        FlayerArrangedRow {
            sideBySide
        } narrowest: {
            sideBySide
        } stacked: {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                labelText.fixedSize(horizontal: false, vertical: true)
                FlayerSegmentPopup(label: title, selection: $selection, items: pairs, form: .fullWidth, disabled: disabledValues)
            }
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .contain)
    }

    private var labelText: some View {
        Text(title).flayerFont(.body).foregroundStyle(isEnabled ? AnyShapeStyle(FlayerPalette.textPrimary) : AnyShapeStyle(FlayerPalette.textDisabled))
    }

    private var sideBySide: some View {
        HStack(alignment: .center, spacing: 0) {
            labelText.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: FlayerSpace.md)
            FlayerSegmentPopup(label: title, selection: $selection, items: pairs, form: .fullWidth, disabled: disabledValues)
                .frame(width: popupWidth)
        }
    }
}

// MARK: - Device row

/// The output device: a glyph by class, the name, a caption of connection and recognition, and 调整 / 完成, which opens the device
/// class menu and the device delay in place (audio-ui-design 1.5). Edits here belong to the device and never switch the mode.
struct AudioDeviceInspectorRow: View {
    let device: AudioEffectController.DeviceRow
    let isAdjusting: Bool
    let toggle: () -> Void
    let source: (any AudioEffectInspecting)?
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var captionColumnWidth = FlayerLocal<CGFloat>(0)

    private var classTitle: String {
        if device.classOverridden { return device.deviceClass.title }
        return device.recognised ? FL("自动（\(device.automaticClass.title)）") : FL("请选择")
    }

    private var buttonTitle: String { isAdjusting ? FL("完成") : FL("调整") }

    private var effectiveCaptionWidth: CGFloat {
        if captionColumnWidth.value > 0 { return captionColumnWidth.value }
        let pill = InspectorFit.chipNaturalWidth(title: buttonTitle, hasSymbol: false, scale: textScale)
        return max(InspectorFit.contentWidth(textScale: textScale) - 30 - FlayerSpace.control * 2 - pill, 1)
    }

    /// Lines of the device caption (I-S5, I2): one line when everything fits (and in Simplified Chinese); otherwise transport and
    /// recognition on the first line (when they fit together without wrapping), and the delay (and any spatial remark) on their own
    /// lines without `" · "` separators. Structured `parts` are never split on `" · "` found inside a part's own text.
    static func captionLines(parts: [String], classOverridden: Bool, font: NSFont, available: CGFloat,
                             language: FlayerL10n.Language = FlayerL10n.current) -> [String] {
        let clean = parts.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return [] }
        let joined = clean.joined(separator: AudioEffectController.captionSeparator)
        guard language != .zhHans, clean.count > 1, available.isFinite, available > 0 else { return [joined] }
        if FlayerFit.textWidth(joined, font: font) <= available { return [joined] }
        let headCount = classOverridden ? 1 : min(2, clean.count)
        let tail = Array(clean.dropFirst(headCount))
        if headCount == 2 {
            let head = clean[0] + AudioEffectController.captionSeparator + clean[1]
            if FlayerFit.textWidth(head, font: font) <= available {
                return [head] + tail
            }
        }
        return Array(clean.prefix(headCount)) + tail
    }

    /// CoreText line breaks of `text` at `width` (trimmed per line), matching SwiftUI's line breaking.
    static func coreTextLines(_ text: String, font: NSFont, width: CGFloat) -> [String] {
        guard !text.isEmpty, width > 0 else { return text.isEmpty ? [] : [text] }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = attributed.length
        let nsString = attributed.string as NSString
        var start = 0
        var lines: [String] = []
        while start < length {
            let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(width)), 1)
            let slice = nsString.substring(with: NSRange(location: start, length: min(count, length - start)))
            lines.append(slice.trimmingCharacters(in: .whitespacesAndNewlines))
            start += count
        }
        return lines
    }

    /// Balanced column width for the multi-line note under "Device delay" (I-C11, I3, D15): keeps the natural line count (four lines in
    /// en, fr, ru, ja) and narrows to 0.9 of `available` (or the widest column above half width that keeps the line count) when the
    /// last line would otherwise be a short orphan ("it reconnects.", "われます。"). Both the 0.9 shortcut and the width search apply
    /// the same orphan predicate.
    static func balancedNoteWidth(_ text: String, font: NSFont, available: CGFloat,
                                  language: FlayerL10n.Language = FlayerL10n.current) -> CGFloat? {
        guard language != .zhHans, !text.isEmpty, available.isFinite, available > 0 else { return nil }
        let natural = coreTextLines(text, font: font, width: available)
        guard natural.count > 1, let last = natural.last else { return nil }
        let hasSeveralWords = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count > 1
        let isOrphan: (String, CGFloat) -> Bool = { line, columnWidth in
            let words = line.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            return (hasSeveralWords && words <= 1)
                || FlayerFit.textWidth(line, font: font) < columnWidth * 0.35
                || (!hasSeveralWords && line.filter(FlayerFit.isVisibleCharacter).count <= FlayerLineBreaks.orphanLimit)
        }
        guard isOrphan(last, available) else { return nil }
        // Japanese: a narrower column is taken only when the system does not then break inside a kanji or katakana run (次 | 回接続時).
        let acceptable: ([String]) -> Bool = { lines in language != .ja || !FlayerFit.japaneseBreaksInsideRun(lines) }
        let floorWidth = max(available * 0.5, ceil(FlayerFit.widestUnbreakable(in: text, font: font)))
        let at90Width = max(floor(available * FlayerLineBreaks.orphanScale), floorWidth)
        if at90Width < available {
            let at90 = coreTextLines(text, font: font, width: at90Width)
            if at90.count == natural.count, let last90 = at90.last, !isOrphan(last90, at90Width), acceptable(at90) {
                return at90Width
            }
        }
        var width = available
        while width - 2 >= floorWidth {
            width -= 2
            let candidate = coreTextLines(text, font: font, width: width)
            if candidate.count > natural.count { break }
            if candidate.count == natural.count, let candidateLast = candidate.last, !isOrphan(candidateLast, width), acceptable(candidate) {
                return width
            }
        }
        return nil
    }

    private var delayNoteText: String {
        FL("播放器已按系统报告的延迟补偿。声音和画面仍对不上时再微调。只用于这台设备，下次连接时自动套用。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            HStack(alignment: .center, spacing: FlayerSpace.control) {
                Image(systemName: device.symbol)
                    .flayerFont(size: FlayerMetrics.inspectorStatusGlyph + 4, weight: .regular).foregroundStyle(FlayerPalette.textPrimary)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(FlayerPalette.fillSubtle))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).flayerFont(.rowLabel, emphasized: true).foregroundStyle(FlayerPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    deviceCaptionView
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    if abs(captionColumnWidth.value - width) > 0.5 { captionColumnWidth.value = width }
                }
                FlayerPillButton(title: buttonTitle, style: .secondary, size: .compact, action: toggle)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, FlayerSpace.xxs)
            if isAdjusting {
                // The device's own settings sit in a panel of the status line's surface, under the device row, so that they do not read as
                // rows of the 音效 section.
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    FlayerArrangementGroup {
                        InspectorMenuRow(label: FL("设备类型"), title: classTitle) {
                            Button { source?.setDeviceClass(nil) } label: { check(FL("自动（\(device.automaticClass.title)）"), on: !device.classOverridden) }
                            Divider()
                            ForEach(AudioDeviceClass.userChoosable, id: \.self) { cls in
                                Button { source?.setDeviceClass(cls) } label: { check(cls.title, on: device.classOverridden && device.deviceClass == cls) }
                            }
                        }
                    }
                    DelayStepper(title: FL("设备延迟"), value: device.delayOffset, step: 0.01, format: FL("%+.2f 秒")) { source?.setDeviceDelay($0) }
                    delayNoteView
                }
                .padding(FlayerSpace.control)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
                .padding(.top, FlayerSpace.xs)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var deviceCaptionView: some View {
        if FlayerL10n.current == .zhHans {
            Text(device.caption).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
        } else {
            let parts = device.captionParts.isEmpty ? (device.caption.isEmpty ? [] : [device.caption]) : device.captionParts
            let lines = Self.captionLines(parts: parts, classOverridden: device.classOverridden,
                                          font: FlayerFit.nsFont(.caption, scale: textScale), available: effectiveCaptionWidth)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    FlayerBalancedTitle(text: line, style: .caption, leading: true)
                        .foregroundStyle(FlayerPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var delayNoteView: some View {
        let note = delayNoteText
        if FlayerL10n.current == .zhHans {
            Text(note).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
        } else {
            AudioBalancedNoteLayout(text: note, scale: textScale) {
                Text(note).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func check(_ title: String, on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}

/// Lays the device-delay note out in the balanced column of `AudioDeviceInspectorRow.balancedNoteWidth`. The CoreText line breaking
/// and the width search run once per proposed width: the result is kept in the layout cache, which SwiftUI drops whenever the text
/// or the text scale (this layout's stored properties) change, so sizing and placement of one pass never repeat the work.
struct AudioBalancedNoteLayout: Layout {
    let text: String
    let scale: CGFloat

    struct Cache {
        /// Balanced column by proposed width (`nil` value: the note is not rebalanced at that width).
        var columns: [CGFloat: CGFloat?] = [:]
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    private func column(_ proposal: ProposedViewSize, cache: inout Cache) -> CGFloat? {
        guard let width = proposal.width else { return nil }
        if let known = cache.columns[width] { return known }
        let computed = AudioDeviceInspectorRow.balancedNoteWidth(text, font: FlayerFit.nsFont(.caption, scale: scale), available: width)
        cache.columns[width] = .some(computed)
        return computed
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        guard let width = column(proposal, cache: &cache) else { return subview.sizeThatFits(proposal) }
        return CGSize(width: width, height: subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let subview = subviews.first else { return }
        let width = column(proposal, cache: &cache) ?? bounds.width
        subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                      proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

// MARK: - Loudness reading

/// How the 当前响度 row is laid out at a width (audio-ui-design 1.7): everything on the label's row; the number dropped first, since the
/// HUD has it; and, when even the word and the bar do not fit beside the label, the label above the control.
enum AudioLoudnessReadoutLayout: Equatable {
    case full, withoutNumber, stacked

    static let barWidth: CGFloat = 58
    static let barHeight: CGFloat = 5

    /// Pure: from the label and the pieces of the control, with the real fonts at `scale`. `available` is the width of the row.
    static func decide(label: String, chip: String?, word: String?, number: String?, available: CGFloat, scale: CGFloat) -> AudioLoudnessReadoutLayout {
        let caption = FlayerFit.nsFont(.caption, scale: scale)
        let body = FlayerFit.nsFont(.body, scale: scale)
        let labelWidth = ceil(FlayerFit.textWidth(label, font: body))
        let gap = FlayerSpace.sm
        var core: CGFloat = barWidth
        if let chip { core += gap + ceil(FlayerFit.textWidth(chip, font: FlayerFit.nsFont(.micro, scale: scale))) + FlayerSpace.md * 2 }
        if let word { core += gap + ceil(FlayerFit.textWidth(word, font: caption)) }
        let withNumber = core + (number.map { gap + ceil(FlayerFit.textWidth($0, font: caption)) } ?? 0)
        let room = available - labelWidth - FlayerSpace.md
        if withNumber <= room { return .full }
        if core <= room { return .withoutNumber }
        return .stacked
    }
}

struct AudioLoudnessReadout: View {
    let readout: AudioEffectController.LoudnessReadout
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var label: String { FL("当前响度") }
    private var chipText: String? { readout.showsJumpChip && !readout.isPaused ? FL("起伏大") : nil }
    private var numberText: String? {
        readout.shortTerm.map { FlayerL10n.decimal("%.0f LUFS", $0) }
    }

    var body: some View {
        let layout = readout.isPaused ? Self.pausedLayout(label: label, scale: textScale)
                                      : AudioLoudnessReadoutLayout.decide(label: label, chip: chipText, word: readout.levelWord ?? "—", number: numberText,
                                                                          available: InspectorFit.contentWidth(textScale: textScale), scale: textScale)
        Group {
            if layout == .stacked {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    labelText
                    control(showNumber: true)
                }
            } else {
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    labelText.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    control(showNumber: layout == .full)
                }
            }
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .combine)
    }

    private static func pausedLayout(label: String, scale: CGFloat) -> AudioLoudnessReadoutLayout {
        let width = InspectorFit.contentWidth(textScale: scale)
        let used = ceil(FlayerFit.textWidth(label, font: FlayerFit.nsFont(.body, scale: scale))) + FlayerSpace.md
            + ceil(FlayerFit.textWidth(FL("暂停时不测量"), font: FlayerFit.nsFont(.caption, scale: scale)))
        return used <= width ? .full : .stacked
    }

    private var labelText: some View { Text(label).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true) }

    @ViewBuilder private func control(showNumber: Bool) -> some View {
        if readout.isPaused {
            Text(FL("暂停时不测量")).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: FlayerSpace.sm) {
                if let chip = chipText { FlayerBadge(text: chip, tone: .warning) }
                bar
                Text(readout.levelWord ?? "—").flayerFont(.caption).foregroundStyle(FlayerPalette.textPrimary)
                if showNumber, let number = numberText {
                    Text(number).flayerFont(.caption).monospacedDigit().foregroundStyle(FlayerPalette.textTertiary)
                        .contentTransition(.numericText(value: readout.shortTerm ?? 0))
                }
            }
            .animation(reduceMotion ? nil : FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: readout.shortTerm)
        }
    }

    /// The level against the target: the fill is the measured level on a scale of the target minus 23 LU to plus 15 LU; the two hairlines
    /// bound the 适中 window (plus and minus 5 LU).
    private var bar: some View {
        let target = readout.target ?? AudioEffectRecipes.nominalTargetLUFS
        let low = target - 23, span = 38.0
        let fraction = readout.shortTerm.map { min(max(($0 - low) / span, 0), 1) } ?? 0
        let ticks = [(-5.0 - -23.0) / span, (5.0 - -23.0) / span]
        return ZStack(alignment: .leading) {
            Capsule().fill(FlayerPalette.trackBackground)
            Capsule().fill(FlayerPalette.textPrimary.opacity(0.85)).frame(width: AudioLoudnessReadoutLayout.barWidth * fraction)
            ForEach(Array(ticks.enumerated()), id: \.offset) { _, t in
                Rectangle().fill(FlayerPalette.textTertiary).frame(width: FlayerMetrics.hairlineWidth, height: AudioLoudnessReadoutLayout.barHeight + 4)
                    .offset(x: AudioLoudnessReadoutLayout.barWidth * t)
            }
        }
        .frame(width: AudioLoudnessReadoutLayout.barWidth, height: AudioLoudnessReadoutLayout.barHeight)
        .accessibilityHidden(true)
    }
}
