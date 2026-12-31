import AppKit
import CoreText
import SwiftUI

// MARK: - Subtitles drawn by the frontend

/// Cues the engine does not render itself (AVFoundation) plus classic 手动字幕.
/// Follows the published subtitle style: size scaled to 1080p, colours, outline,
/// shadow, background box and bottom margin.
struct SubtitleOverlayView: View {
    let session: FlayerSession
    /// True while the floating transport is on screen; the cue then sits above it instead of behind it.
    var liftsAboveTransport = false

    var body: some View {
        let model = session.model
        let style = model.subtitleStyle
        let manual = session.ui.manualSubtitle ?? ""
        let cue = model.capabilities.rendersSubtitlesInEngine ? nil : model.subtitleCue
        GeometryReader { proxy in
            let scale = max(proxy.size.height / 1080, 0.35)
            VStack(spacing: 6 * scale) {
                Spacer(minLength: 0)
                if let secondary = cue?.secondary {
                    cueText(secondary, style: style, size: style.fontSize * 0.78 * scale, scale: scale)
                }
                if let primary = cue?.primary {
                    cueText(primary, style: style, size: style.fontSize * scale, scale: scale)
                }
                if !manual.isEmpty {
                    cueText(AttributedString(manual), style: style, size: style.fontSize * scale, scale: scale)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, proxy.size.width * 0.06)
            .padding(.bottom, bottomPadding(in: proxy.size, style: style))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(cue == nil && manual.isEmpty)
    }

    private func bottomPadding(in size: CGSize, style: FlayerSubtitleStyle) -> CGFloat {
        let margin = size.height * style.bottomMarginPercent / 100
        let atBottom = session.controller.commandRuntime?.videoService?.preferences.subtitlesAtBottom == true
        guard liftsAboveTransport, !atBottom else { return margin }
        return max(margin, FlayerMetrics.transportClearance(windowWidth: size.width))
    }

    private func cueText(_ text: AttributedString, style: FlayerSubtitleStyle, size: Double, scale: Double) -> some View {
        let outline = Color(rgba: style.outlineColorRGBA)
        let width = style.outlineWidth * scale
        return Text(text)
            .font(style.fontName.map { .custom($0, size: size) } ?? .system(size: size, weight: .semibold))
            .foregroundStyle(Color(rgba: style.textColorRGBA))
            .multilineTextAlignment(.center)
            .shadow(color: outline, radius: width * 0.5)
            .shadow(color: outline, radius: width * 0.5)
            .shadow(color: outline.opacity(0.9), radius: 0, x: style.shadowOffset * scale, y: style.shadowOffset * scale)
            .padding(.horizontal, style.backgroundRGBA & 0xFF > 0 ? 10 * scale : 0)
            .padding(.vertical, style.backgroundRGBA & 0xFF > 0 ? 3 * scale : 0)
            .background(RoundedRectangle(cornerRadius: 4 * scale).fill(Color(rgba: style.backgroundRGBA)))
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension Color {
    /// 0xRRGGBBAA.
    init(rgba: UInt32) {
        self.init(hex: rgba >> 8, opacity: Double(rgba & 0xFF) / 255)
    }
}

// MARK: - Playback information (播放信息)

struct PlaybackInfoHUD: View {
    let session: FlayerSession
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var layoutMemo: HUDLayoutMemo

    init(session: FlayerSession, memo: HUDLayoutMemo? = nil) {
        self.session = session
        _layoutMemo = StateObject(wrappedValue: memo ?? HUDLayoutMemo())
    }

    /// Every label of the card, so the label column is the same for each row and does not move when a row appears.
    private var labels: [String] {
        [FL("内核"), FL("视频"), FL("音频"), FL("音效"), FL("响度"), FL("码率"), FL("显示", context: "display"), FL("同步"), FL("缓存"), FL("位置", context: "playback")]
    }

    /// The widest the card grows when a language needs a wide label column (P7).
    static let maximumWidth: CGFloat = 440

    /// The label column (G1, P7): as wide as the widest label in the language in use, at most half of the widest card's text
    /// width, never cutting a word; the Simplified Chinese layout keeps its 32 pt minimum. The values wrap in the rest.
    private var labelColumn: CGFloat {
        // Two points of slack keep a label from wrapping on a rounding difference.
        max(FlayerSpace.xxl, ceil(FlayerFit.labelColumnWidth(labels: labels, font: FlayerFit.nsFont(.caption, scale: textScale),
                                                             cap: (Self.maximumWidth - FlayerSpace.md * 2) / 2)) + 2)
    }

    /// The card keeps its width of 340 pt (the Simplified Chinese layout) as long as the values keep their 276 pt next to the
    /// label column and the widest value piece fits there; a wider label column or a longer piece makes the card grow, up to
    /// `maximumWidth` (which lies inside the video area at the minimum window width), so the values do not become a narrow strip and
    /// no piece has to break inside itself (F4). `widestPiece` is the one-line width of the widest piece of any value.
    static func cardWidth(labelColumn: CGFloat, widestPiece: CGFloat = 0) -> CGFloat {
        let values = FlayerMetrics.hudWidth - FlayerSpace.md * 2 - FlayerSpace.xxl - FlayerSpace.sm
        let needed = labelColumn + FlayerSpace.sm + max(values, widestPiece) + FlayerSpace.md * 2
        return min(max(FlayerMetrics.hudWidth, needed), maximumWidth)
    }

    /// The pieces a value row is made of: a value wraps only between pieces, never inside one. A row's values are separated by " · ",
    /// and a value may hold " / " ("dropped 0 / decoder dropped 0", "00:12 / 01:00:00"); both separators are places where a line may
    /// end, and the separator stays at the end of the piece before it, as it does in the running text.
    static func pieces(of values: [String?]) -> [String] {
        let texts = values.compactMap { $0 }.filter { !$0.isEmpty }
        var result: [String] = []
        for (index, text) in texts.enumerated() {
            let parts = text.components(separatedBy: " / ")
            for (partIndex, part) in parts.enumerated() {
                let last = partIndex == parts.count - 1
                result.append(part + (last ? (index == texts.count - 1 ? "" : " ·") : " /"))
            }
        }
        return result
    }

    /// Lines of a `" · "`-joined HUD value in the non-Chinese layouts (I-S5, I2): one line when everything fits; otherwise whole
    /// pieces are packed greedily, as many per line as fit, joined by `" · "`; a new line starts only at a piece boundary, so a line
    /// never begins or ends with the separator. A single piece still wider than `available` keeps its own lines, split at `" / "`
    /// (the balanced break is applied to each line afterwards). Structured elements of `values` are never split on `" · "` found in
    /// their own text (a device named "Desk · Speakers" stays one piece).
    static func valueLines(of values: [String?], font: NSFont, available: CGFloat) -> [String] {
        let items = values.compactMap { $0 }.filter { !$0.isEmpty }
        guard !items.isEmpty else { return [] }
        let joined = items.joined(separator: " · ")
        guard available.isFinite, available > 0, FlayerFit.textWidth(joined, font: font) > available else { return [joined] }
        var result: [String] = []
        var current = ""
        for item in items {
            if FlayerFit.textWidth(item, font: font) > available {
                if !current.isEmpty { result.append(current); current = "" }
                if item.contains(" / ") {
                    let parts = item.components(separatedBy: " / ")
                    var line = ""
                    for (index, part) in parts.enumerated() {
                        let piece = part + (index < parts.count - 1 ? " /" : "")
                        let candidate = line.isEmpty ? piece : line + " " + piece
                        if line.isEmpty || FlayerFit.textWidth(candidate, font: font) <= available { line = candidate }
                        else { result.append(line); line = piece }
                    }
                    if !line.isEmpty { result.append(line) }
                } else {
                    result.append(item)
                }
                continue
            }
            let candidate = current.isEmpty ? item : current + " · " + item
            if current.isEmpty || FlayerFit.textWidth(candidate, font: font) <= available {
                current = candidate
            } else {
                result.append(current)
                current = item
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Pre-measured HUD value line (I4): known-fitting lines render as plain `Text`; overflowing pieces carry their display text and
    /// balanced column width so sizing, placement and subsequent playback position updates do not measure or typeset them again.
    struct ResolvedLine: Equatable {
        let text: String
        let fitsSingleLine: Bool
        let shownText: String
        let accessibilityLabel: String?
        let balancedWidth: CGFloat?
    }

    /// Balanced column width of `text` computed with a single `CTTypesetter` reused across every candidate width (I4), matching
    /// `FlayerFit.balancedTitleWidth`.
    static func balancedWidthReusingTypesetter(_ text: String, font: NSFont, available: CGFloat,
                                               onTypesetterCreated: (() -> Void)? = nil) -> CGFloat? {
        guard !text.isEmpty, available.isFinite, available > 0 else { return nil }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        onTypesetterCreated?()
        let length = attributed.length
        let nsString = attributed.string as NSString

        func lineBreak(at width: CGFloat) -> FlayerFit.TitleBreak {
            var start = 0, lines = 0
            var previous = NSRange(location: 0, length: 0)
            var last = NSRange(location: 0, length: 0)
            while start < length {
                let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(width)), 1)
                previous = last
                last = NSRange(location: start, length: min(count, length - start))
                start += count
                lines += 1
            }
            let line = nsString.substring(with: last)
            let parts = line.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            let words = parts.count
            var detached = false
            if FlayerL10n.current != .zhHans, lines > 1, words == 2, let firstWord = parts.first {
                let unitChars = firstWord.filter(FlayerFit.isVisibleCharacter)
                let prevLine = nsString.substring(with: previous).trimmingCharacters(in: .whitespacesAndNewlines)
                if (1...4).contains(unitChars.count),
                   unitChars.allSatisfy({ $0.isASCII && $0.isLetter }),
                   let tail = prevLine.filter(FlayerFit.isVisibleCharacter).last, tail.isNumber {
                    detached = true
                }
            }
            return FlayerFit.TitleBreak(lines: lines, lastLineWords: words,
                                        lastLineCharacters: line.filter(FlayerFit.isVisibleCharacter).count, detachedUnit: detached)
        }

        let natural = lineBreak(at: available)
        guard FlayerFit.isLoneLastWord(text, natural) else { return nil }
        var width = available
        let floorWidth = max(available * 0.5, ceil(FlayerFit.widestJoinedPiece(in: text, font: font)))
        while width - 2 >= floorWidth {
            width -= 2
            let result = lineBreak(at: width)
            if result.lines > natural.lines { return nil }
            if !FlayerFit.isLoneLastWord(text, result) { return width }
        }
        return nil
    }

    /// Memoizes HUD measurements and overflowing-piece width decisions across playback position ticks (I4). Holds no `@Published`
    /// state so reads/writes during `body` never schedule invalidations.
    @MainActor final class HUDLayoutMemo: ObservableObject {
        private struct ColumnKey: Hashable {
            let language: FlayerL10n.Language
            let scaleBits: UInt64
        }
        private struct WidthKey: Hashable {
            let scaleBits: UInt64
            let values: [String]
        }
        private struct RowKey: Hashable {
            let language: FlayerL10n.Language
            let scaleBits: UInt64
            let availableBits: UInt64
            let values: [String]
        }
        private struct PieceKey: Hashable {
            let language: FlayerL10n.Language
            let scaleBits: UInt64
            let availableBits: UInt64
            let text: String
        }

        private var columns: [ColumnKey: CGFloat] = [:]
        private var widestPieces: [WidthKey: CGFloat] = [:]
        private var rows: [RowKey: [ResolvedLine]] = [:]
        private var pieces: [PieceKey: ResolvedLine] = [:]

        private(set) var typesetterCreations = 0
        private(set) var overflowResolves = 0

        func labelColumn(language: FlayerL10n.Language, scale: CGFloat, compute: () -> CGFloat) -> CGFloat {
            let key = ColumnKey(language: language, scaleBits: Double(scale).bitPattern)
            if let cached = columns[key] { return cached }
            let value = compute()
            columns[key] = value
            return value
        }

        func widestPiece(of values: [String?], font: NSFont, scale: CGFloat) -> CGFloat {
            let clean = values.compactMap { $0 }.filter { !$0.isEmpty }
            guard !clean.isEmpty else { return 0 }
            let key = WidthKey(scaleBits: Double(scale).bitPattern, values: clean)
            if let cached = widestPieces[key] { return cached }
            if widestPieces.count >= 64 { widestPieces.removeAll(keepingCapacity: true) }
            let width = PlaybackInfoHUD.pieces(of: clean).map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
            widestPieces[key] = width
            return width
        }

        func resolvedLines(for values: [String?], font: NSFont, available: CGFloat, scale: CGFloat,
                           language: FlayerL10n.Language) -> [ResolvedLine] {
            let clean = values.compactMap { $0 }.filter { !$0.isEmpty }
            guard !clean.isEmpty else { return [] }
            let scaleBits = Double(scale).bitPattern
            let availableBits = Double(available).bitPattern
            let rowKey = RowKey(language: language, scaleBits: scaleBits, availableBits: availableBits, values: clean)
            if let cached = rows[rowKey] { return cached }
            if rows.count >= 64 { rows.removeAll(keepingCapacity: true) }
            let lines = PlaybackInfoHUD.valueLines(of: clean, font: font, available: available)
            let resolved = lines.map { line -> ResolvedLine in
                let pieceKey = PieceKey(language: language, scaleBits: scaleBits, availableBits: availableBits, text: line)
                if let cachedPiece = pieces[pieceKey] { return cachedPiece }
                let fits = !available.isFinite || available <= 0 || FlayerFit.textWidth(line, font: font) <= available
                let entry: ResolvedLine
                if fits {
                    entry = ResolvedLine(text: line, fitsSingleLine: true, shownText: line, accessibilityLabel: nil, balancedWidth: nil)
                } else {
                    overflowResolves += 1
                    let shown = FlayerFit.displayText(line, font: font, width: available, language: language)
                    let a11y = FlayerFit.accessibleLabel(shown: shown, original: line)
                    let balanced = PlaybackInfoHUD.balancedWidthReusingTypesetter(shown, font: font, available: available) {
                        self.typesetterCreations += 1
                    }
                    entry = ResolvedLine(text: line, fitsSingleLine: false, shownText: shown, accessibilityLabel: a11y, balancedWidth: balanced)
                }
                if pieces.count >= 128 { pieces.removeAll(keepingCapacity: true) }
                pieces[pieceKey] = entry
                return entry
            }
            rows[rowKey] = resolved
            return resolved
        }
    }

    /// The gap between two pieces on a line: one space of the value font, as in the running text.
    private var pieceGap: CGFloat { FlayerFit.textWidth(" ", font: FlayerFit.nsFont(.mono, scale: textScale)) }

    private struct CardRow {
        let label: String
        let values: [String?]
        /// Values used for card-width sizing and Simplified Chinese piece flow when a row prefers staying on one line if the card can
        /// widen (`响度`), while still carrying structured pieces in `values` when it overflows.
        var widthValues: [String?]? = nil
    }

    private var cardRows: [CardRow] {
        let model = session.model
        let media = model.media
        let stats = model.stats
        let audio = AudioEffectInspectorSources.source(for: session)
        let _ = audio?.changes.count
        let effects = audio?.inspectorState
        let hasMedia = media != nil && effects?.availability != .noMedia
        let showLoudness = hasMedia && (effects?.loudness.isVisible == true || effects?.availability == .passthrough)
        return [
            CardRow(label: FL("内核"), values: [media.map { $0.engine == .mpv ? "mpv" : "AVFoundation" }, media?.renderer, media.map { $0.hardwareDecoding ? FL("硬件解码") : FL("软件解码") }]),
            CardRow(label: FL("视频"), values: [media?.videoCodec?.components(separatedBy: " / ").first, media?.videoProfile, size(media), media?.framesPerSecond.map { FlayerL10n.decimal("%.3f fps", $0) },
                       media?.bitDepth.map { "\($0) bit" }]),
            CardRow(label: FL("音频"), values: [media?.audioCodec?.components(separatedBy: " / ").first, media?.audioChannels.map { FL("\($0) 声道") }, media?.audioSampleRate.map { "\($0) Hz" }]),
            // Structured pieces from the policy so a literal " · " in a device name is never split (B5, I-S5, I2).
            CardRow(label: FL("音效"), values: hasMedia ? (effects?.hudEffectPieces ?? []) : []),
            CardRow(label: FL("响度"), values: showLoudness ? (effects?.hudLoudnessPieces ?? ["—"]) : [],
                    widthValues: [showLoudness ? effects?.hudLoudness : nil]),
            CardRow(label: FL("码率"), values: [rate(stats?.videoBitrate ?? media?.bitrate).map { FL("视频 ") + $0 }, rate(stats?.audioBitrate).map { FL("音频 ") + $0 }]),
            CardRow(label: FL("显示", context: "display"), values: [stats?.displayFPS.map { FlayerL10n.decimal("%.2f fps", $0) },
                       stats.map { FL("丢帧 \($0.droppedFrames) / 解码丢帧 \($0.decoderDroppedFrames)") }]),
            CardRow(label: FL("同步"), values: [stats?.avSyncSeconds.map { FlayerL10n.decimal(FL("音画差 %+.3f s"), $0) }, AudioEffectPolicy.hudAudioDelay(user: model.audioDelay, deviceOffset: hasMedia ? (effects?.hudDeviceDelaySeconds ?? 0) : 0),
                       model.subtitleDelay != 0 ? FlayerL10n.decimal(FL("字幕延迟 %+.2f s"), model.subtitleDelay) : nil]),
            CardRow(label: FL("缓存"), values: [stats?.cacheSeconds.map { FlayerL10n.decimal(FL("%.1f 秒"), $0) },
                       // While the film is paused nobody waits for data and the meter rests: the engine says how fast its buffer fills.
                       (model.phase == .paused ? stats?.downloadBytesPerSecond : session.bufferStatus.readBytesPerSecond).flatMap { $0 >= 1 ? FlayerFileFacts.speed($0) : nil }]),
            // The playback position, not a place: its own context (E2).
            CardRow(label: FL("位置", context: "playback"), values: [FlayerFormat.time(model.position) + " / " + (model.duration.map(FlayerFormat.time) ?? "--:--"),
                       abs(model.rate - 1) > 0.001 ? FlayerFormat.rate(model.rate) : nil]),
        ]
    }

    var body: some View {
        let language = FlayerL10n.current
        let rows = cardRows
        let font = FlayerFit.nsFont(.mono, scale: textScale)
        let widestPiece = rows.map { layoutMemo.widestPiece(of: $0.widthValues ?? $0.values, font: font, scale: textScale) }.max() ?? 0
        let column = layoutMemo.labelColumn(language: language, scale: textScale) { labelColumn }
        let width = Self.cardWidth(labelColumn: column, widestPiece: ceil(widestPiece) + 2)
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(FL("播放信息")).flayerFont(.groupLabel).tracking(0.6).foregroundStyle(FlayerPalette.textSecondary)
                .flayerLayoutProbe("player.hud.heading")
            ForEach(Array(rows.enumerated()), id: \.offset) { _, entry in
                row(entry, column: column, valueWidth: width - FlayerSpace.md * 2 - column - FlayerSpace.sm, font: font, language: language)
            }
        }
        .padding(FlayerSpace.md)
        .frame(width: width, alignment: .leading)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
        .flayerShadow(.hud)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func row(_ entry: CardRow, column: CGFloat, valueWidth: CGFloat, font: NSFont, language: FlayerL10n.Language) -> some View {
        if language == .zhHans {
            let pieces = Self.pieces(of: entry.widthValues ?? entry.values)
            if !pieces.isEmpty {
                HStack(alignment: .top, spacing: FlayerSpace.sm) {
                    rowLabel(entry.label, column: column)
                    // Simplified Chinese keeps its piece flow unchanged (G8, I-S5).
                    FlayerFlowLayout(spacing: pieceGap, lineSpacing: 0) {
                        ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                            Text(piece).flayerFont(.mono).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(width: valueWidth, alignment: .leading)
                }
            }
        } else {
            let lines = layoutMemo.resolvedLines(for: entry.values, font: font, available: valueWidth, scale: textScale, language: language)
            if !lines.isEmpty {
                HStack(alignment: .top, spacing: FlayerSpace.sm) {
                    rowLabel(entry.label, column: column)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            if line.fitsSingleLine {
                                Text(line.text)
                                    .flayerFont(.mono)
                                    .foregroundStyle(FlayerPalette.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                HUDOverflowPieceLayout(columnWidth: line.balancedWidth) {
                                    if let a11y = line.accessibilityLabel {
                                        Text(line.shownText).flayerFont(.mono).accessibilityLabel(a11y)
                                    } else {
                                        Text(line.shownText).flayerFont(.mono)
                                    }
                                }
                                .foregroundStyle(FlayerPalette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(width: valueWidth, alignment: .leading)
                }
            }
        }
    }

    func rowLabel(_ text: String, column: CGFloat) -> some View {
        Text(text).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
            .frame(width: column, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            .flayerLayoutProbe("player.hud.label." + text)
    }

    private func size(_ media: FlayerMediaInfo?) -> String? {
        guard let w = media?.width, let h = media?.height, w > 0, h > 0 else { return nil }
        return "\(w)×\(h)"
    }

    private func rate(_ bits: Double?) -> String? {
        guard let bits, bits > 0 else { return nil }
        return bits >= 1_000_000 ? FlayerL10n.decimal("%.2f Mbps", bits / 1_000_000) : FlayerL10n.decimal("%.0f kbps", bits / 1000)
    }
}

/// Places an overflowing HUD piece in its pre-computed balanced column (`columnWidth`) without measuring or typesetting again in
/// sizing or placement (I4).
private struct HUDOverflowPieceLayout: Layout {
    let columnWidth: CGFloat?

    private func resolvedColumn(for proposal: ProposedViewSize) -> CGFloat? {
        guard let offered = proposal.width, offered.isFinite, offered > 0 else { return nil }
        guard let columnWidth else { return nil }
        return min(columnWidth, offered)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        guard let width = resolvedColumn(for: proposal) else { return subview.sizeThatFits(proposal) }
        return CGSize(width: width, height: subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let width = resolvedColumn(for: proposal) ?? bounds.width
        subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                      proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

/// 简要信息: clock and position kept on screen while the chrome is hidden.
struct BriefInfoView: View {
    let session: FlayerSession

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(at: context.date)
        }
        .allowsHitTesting(false)
    }

    func content(at date: Date) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            Group { Text(FlayerFileFacts.clock(date)) }
                .foregroundStyle(FlayerPalette.textSecondary)
            Rectangle().fill(FlayerPalette.hairlineStrong)
                .frame(width: 0.5, height: 10)
                .accessibilityHidden(true)
            if session.model.live == nil {
                Text(FlayerFormat.time(session.model.position) + " / " + (session.model.duration.map(FlayerFormat.time) ?? "--:--"))
            } else {
                Text(FL("直播"))
            }
        }
        .flayerFont(.time)
        .foregroundStyle(FlayerPalette.textPrimary)
        .padding(.horizontal, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .flayerGlass(.chrome, in: Capsule())
        .flayerShadow(.hud)
    }
}

// MARK: - Translation progress

@MainActor
enum TranslationPill {
    /// The job the note beside the title is about: one at work, else the last one if it failed.
    static func shownJob(in session: FlayerSession) -> FlayerTranslationJob? {
        let jobs = session.model.translationJobs
        if let job = jobs.last(where: { $0.state == .running || $0.state == .preparing }) { return job }
        guard let last = jobs.last, case .failed = last.state else { return nil }
        return last
    }
}

// MARK: - Mini mode

/// The mini window is only the picture. Under the pointer: back, play and forward in the middle, a line at the lower edge, and in the
/// corners close and the way back to the full window.
struct MiniChromeView: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let model = session.model
        let hasLine = model.live == nil || model.duration != nil
        ZStack {
            shade
            HStack(spacing: RoomMetrics.miniSignGap) {
                PlayerSign(symbol: "gobackward.10", label: FL("后退 10 秒"), glyph: RoomMetrics.miniSeekGlyph, size: RoomMetrics.miniCorner,
                           isEnabled: model.capabilities.canSeek) { session.seekRelative(-10) }
                    .flayerLayoutProbe("player.mini.seekBack")
                PlayerSign(symbol: session.isPlaying ? "pause.fill" : "play.fill", label: session.isPlaying ? FL("暂停") : FL("播放"),
                           glyph: RoomMetrics.miniPlayGlyph, size: RoomMetrics.miniCorner) { session.togglePlay() }
                    .flayerLayoutProbe("player.mini.play")
                PlayerSign(symbol: "goforward.10", label: FL("前进 10 秒"), glyph: RoomMetrics.miniSeekGlyph, size: RoomMetrics.miniCorner,
                           isEnabled: model.capabilities.canSeek) { session.seekRelative(10) }
                    .flayerLayoutProbe("player.mini.seekForward")
            }
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    PlayerSign(symbol: "xmark", label: FL("关闭", context: "close"), glyph: RoomMetrics.miniCornerGlyph, size: RoomMetrics.miniCorner) {
                        session.window?.performClose(nil)
                    }
                    .flayerLayoutProbe("player.mini.close")
                    Spacer(minLength: 0)
                    PlayerSign(symbol: "arrow.up.left.and.arrow.down.right", label: FL("退出迷你模式"), glyph: RoomMetrics.miniCornerGlyph, size: RoomMetrics.miniCorner) {
                        session.onWindowCommand?(.toggleMini)
                    }
                    .flayerLayoutProbe("player.mini.exit")
                }
                .padding([.top, .horizontal], RoomMetrics.miniCornerInset)
                Spacer(minLength: 0)
                if hasLine {
                    ScrubberView(session: session, height: RoomMetrics.miniLineHit, trackColor: RoomPalette.miniTrack, loadedColor: FlayerPalette.OnVideo.trackBuffered)
                        .padding(.horizontal, RoomMetrics.miniLineInset)
                        .padding(.bottom, RoomMetrics.miniLineBottom)
                        .flayerLayoutProbe("player.mini.line")
                }
            }
        }
        // The title has no place on so small a picture; it is still said.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.live?.roomTitle ?? model.media?.title ?? "")
    }

    private var shade: some View {
        GeometryReader { proxy in
            ZStack {
                RadialGradient(colors: RoomPalette.miniCentre, center: .center, startRadius: 0, endRadius: proxy.size.width / 2)
                LinearGradient(stops: RoomPalette.miniEdges, startPoint: .top, endPoint: .bottom)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Audio-only backdrop

/// Album art (or a calm gradient) behind audio-only media instead of a black frame.
struct AudioOnlyBackdrop: View {
    let session: FlayerSession
    /// nil is the separate mini player; a normal window passes zero or the inspector's trailing column.
    var inspectorInset: CGFloat? = nil

    static func isShown(in session: FlayerSession) -> Bool {
        session.model.media?.isAudioOnly == true && !session.ui.options.keepVideoInterfaceForAudio
    }

    var body: some View {
        let media = session.model.media
        let art = media?.artwork.flatMap { NSImage(data: $0) }
        Group {
            if let inspectorInset {
                GeometryReader { proxy in
                    let size = proxy.size
                    let width = max(0, size.width - inspectorInset)
                    let gutter = max(FlayerSpace.xl, min(FlayerMetrics.airPlayBackdropGutter, width / 8))
                    // The line and the row under it keep their places while the controls fade.
                    let transport = RoomMetrics.playerLineTop
                    // The column is centred between two equal distances; where it does not fit there, it may reach up to
                    // just below the top bar. Neither depends on whether the chrome is visible.
                    let topBar = RoomMetrics.playerBackFullscreen.y + RoomMetrics.playerBackButton + FlayerSpace.sm
                    let below = max(topBar, transport) + FlayerSpace.xs
                    let above = topBar + FlayerSpace.xs
                    let artworkSize = art == nil ? FlayerMetrics.audioPlaceholder : FlayerMetrics.audioArtworkMax
                    AudioBackdropPlacement(headroom: below - above) {
                        // The subtitle is the last thing to give way.
                        ViewThatFits(in: .vertical) {
                            column(art, artworkSize: artworkSize, headroom: below - above, showsSubtitle: true)
                            column(art, artworkSize: artworkSize, headroom: below - above, showsSubtitle: false)
                        }
                    }
                    .frame(width: max(0, width - 2 * gutter), height: max(0, size.height - above - below))
                    .padding(.top, above)
                    .frame(width: width, height: size.height, alignment: .top)
                    .frame(width: size.width, height: size.height, alignment: .leading)
                    .background {
                        background(art)
                            .frame(width: size.width, height: size.height)
                            .clipped()
                            .flayerLayoutProbe("player.audio.background")
                    }
                }
            } else {
                GeometryReader { proxy in
                    let size = proxy.size
                    let horizontal = FlayerSpace.lg
                    let vertical = FlayerSpace.xs
                    let artworkSize = art == nil ? FlayerMetrics.audioPlaceholder : FlayerMetrics.audioArtworkMax
                    AudioBackdropPlacement(headroom: 0) {
                        ViewThatFits(in: .vertical) {
                            column(art, artworkSize: artworkSize, headroom: 0, showsSubtitle: true, titleLines: 1)
                            column(art, artworkSize: artworkSize, headroom: 0, showsSubtitle: false, titleLines: 1)
                        }
                    }
                    .frame(width: max(0, size.width - 2 * horizontal), height: max(0, size.height - 2 * vertical))
                    .frame(width: size.width, height: size.height, alignment: .center)
                    .background {
                        background(art)
                            .frame(width: size.width, height: size.height)
                            .clipped()
                            .flayerLayoutProbe("player.audio.background")
                    }
                }
                .flayerTextScaleCap(1.15)
            }
        }
        .allowsHitTesting(false)
    }

    private func column(_ art: NSImage?, artworkSize: CGFloat, headroom: CGFloat, showsSubtitle: Bool, titleLines: Int = 2) -> some View {
        let media = session.model.media
        return AudioBackdropColumn(artworkSize: artworkSize, headroom: headroom) {
            artwork(art).flayerLayoutProbe("player.audio.art")
            if let title = media?.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                titleLabel(title, lines: titleLines).flayerLayoutProbe("player.audio.title")
            }
            if showsSubtitle, let subtitle = media?.subtitle, !subtitle.isEmpty {
                Text(subtitle).flayerFont(.body).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .flayerLayoutProbe("player.audio.subtitle")
            }
        }
        .flayerLayoutProbe("player.audio.column")
    }

    @ViewBuilder private func background(_ art: NSImage?) -> some View {
        if let art {
            Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                .blur(radius: FlayerSpace.xxl * 2).opacity(FlayerMetrics.audioBackdropArtOpacity).clipped()
        } else {
            RadialGradient(colors: [FlayerPalette.audioBackdropGlow, FlayerPalette.OnVideo.canvas],
                           center: .center, startRadius: 20, endRadius: 520)
        }
    }

    private func artwork(_ art: NSImage?) -> some View {
        Group {
            if let art {
                Image(nsImage: art).resizable().aspectRatio(contentMode: .fit)
            } else {
                GeometryReader { proxy in
                    placeholder(glyphSize: min(FlayerGlyph.mega, min(proxy.size.width, proxy.size.height) / 2))
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
        .flayerShadow(.hud)
    }

    private func placeholder(glyphSize: CGFloat) -> some View {
        Image(systemName: "music.note").font(.flayerGlyph(glyphSize, weight: .light))
            .foregroundStyle(FlayerPalette.played)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.fillSubtle))
    }

    private func titleLabel(_ title: String, lines: Int = 2) -> some View {
        Text(title)
            .flayerFont(.heroTitle).foregroundStyle(FlayerPalette.textPrimary)
            .lineLimit(lines).multilineTextAlignment(.center).truncationMode(.tail)
    }
}

/// Preserve the wrapped text's measured height. Give up art size first, then spacing if the art is at its floor. `headroom`
/// is the part of the offered height above the centred area; a column taller than that area uses it.
private struct AudioBackdropColumn: Layout {
    let artworkSize: CGFloat
    let headroom: CGFloat
    private static let minimumArtworkSize: CGFloat = 72

    /// Without a height this is the smallest column, which is what `ViewThatFits` compares.
    private func allocation(width: CGFloat, height: CGFloat?, subviews: Subviews) -> (art: ProposedViewSize, artHeight: CGFloat, gap: CGFloat, text: [CGFloat]) {
        let text = subviews.dropFirst().map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let centred = height.map { $0 - headroom } ?? 0
        let available = centred - text.reduce(0, +)
        let gaps = CGFloat(text.count)
        let side = max(Self.minimumArtworkSize, min(artworkSize, width))
        let art = ProposedViewSize(width: side, height: max(Self.minimumArtworkSize, min(side, available - gaps * FlayerSpace.pill)))
        // A cover that is wider than it is high takes less than the offered height.
        let artHeight = subviews.first?.sizeThatFits(art).height ?? 0
        let gap = gaps == 0 ? 0 : min(FlayerSpace.pill, max(FlayerSpace.xs, (available - artHeight) / gaps))
        return (art, artHeight, gap, text)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? artworkSize
        let layout = allocation(width: width, height: proposal.height, subviews: subviews)
        return CGSize(width: width, height: layout.artHeight + layout.text.reduce(0, +) + layout.gap * CGFloat(layout.text.count))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let art = subviews.first else { return }
        let layout = allocation(width: bounds.width, height: proposal.height, subviews: subviews)
        art.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: layout.art)
        var y = bounds.minY + layout.artHeight
        for (text, height) in zip(subviews.dropFirst(), layout.text) {
            y += layout.gap
            text.place(at: CGPoint(x: bounds.midX, y: y), anchor: .top,
                       proposal: ProposedViewSize(width: bounds.width, height: nil))
            y += height
        }
    }
}

/// Centres its child below `headroom`; a child that is too tall for that keeps the lower end and reaches into the headroom.
private struct AudioBackdropPlacement: Layout {
    let headroom: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let offered = ProposedViewSize(bounds.size)
        guard let child = subviews.first else { return }
        let height = child.sizeThatFits(offered).height
        let lift = max(0, (bounds.height - headroom - height) / 2)
        child.place(at: CGPoint(x: bounds.midX, y: bounds.maxY - lift), anchor: .bottom, proposal: offered)
    }
}
