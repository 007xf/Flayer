import AppKit
import Foundation
import ImageIO

// The pure rules of the drive browser's grid and list (drive-browser spec 2.3, 2.4, 2.5, 4): what an item is, what its title and
// caption say, what the click does, how a selection grows, how many columns fit, and what the generated picture is made of.
// No views, no clocks, no I/O, so that every rule can be tested.

// MARK: - What an entry is

enum DriveItemKind: Equatable, Sendable {
    case folder, video, audio, subtitle

    init(_ entry: NetworkShareEntry) {
        switch entry.kind {
        case .folder: self = .folder
        case .subtitle: self = .subtitle
        case .media: self = PlaylistStore.isAudioFile(entry.url) ? .audio : .video
        }
    }

    /// Videos and audio files can be selected, marked and played; folders and subtitle files cannot.
    var isMedia: Bool { self == .video || self == .audio }
}

// MARK: - Texts of a tile and a row

enum DriveItemText {
    /// The file name without its extension (a name that is only an extension stays as it is).
    static func baseName(_ name: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    /// A recognised episode reads `第 3 集` and, when an online title or parsed episode title is known, `第 3 集 · 晨间集合`
    /// (online title wins when present); a film or an unrecognised file reads as its file name without the extension.
    static func title(name: String, episode: Int?, episodeTitle: String?, fallbackEpisodeTitle: String? = nil) -> String {
        guard let episode else { return FlayerDisplayText.displayName(baseName(name)) }
        let label = FL("第 \(episode) 集")
        let chosen = [episodeTitle, fallbackEpisodeTitle]
            .compactMap { $0.map(FlayerDisplayText.sanitized)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let chosen else { return label }
        return label + " · " + chosen
    }

    /// The fraction of a file that was watched while it is in progress; nil otherwise.
    static func progress(_ state: DriveWatchState?) -> Double? {
        guard let state, state.phase == .inProgress, let position = state.position, let duration = state.duration, duration > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }

    /// The seconds left of a file in progress, when its duration is known.
    static func remainingSeconds(_ state: DriveWatchState?) -> Double? {
        guard let state, state.phase == .inProgress, let position = state.position, let duration = state.duration, duration > position else { return nil }
        return duration - position
    }

    /// The caption under a grid tile: the size and, when known, the progress text, `已看完` or the duration, joined by ` · `.
    static func caption(size: Int64?, state: DriveWatchState?) -> String? {
        var parts: [String] = []
        if let size { parts.append(FlayerFileFacts.size(size)) }
        switch state?.phase ?? .unwatched {
        case .watched: parts.append(FL("已看完"))
        case .inProgress:
            if let text = remainingSeconds(state).flatMap(HomeRules.remainingText(seconds:)) {
                parts.append(text)
            } else if let duration = state?.duration.flatMap(TitleDetailFormat.duration(seconds:)) {
                parts.append(duration)
            }
        case .unwatched:
            if let duration = state?.duration.flatMap(TitleDetailFormat.duration(seconds:)) { parts.append(duration) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Line 3 of a list row: `1.9 GB · 24 分钟 · 修改于 11月18日`; only the parts that are known.
    static func facts(size: Int64?, duration: Double?, modified: Date?) -> String? {
        var parts: [String] = []
        if let size { parts.append(FlayerFileFacts.size(size)) }
        if let duration, let text = TitleDetailFormat.duration(seconds: duration) { parts.append(text) }
        if let modified { parts.append(FL("修改于 \(verbatim: modifiedText(modified))")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func modifiedText(_ date: Date, locale: Locale = FlayerL10n.locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale).month(.abbreviated).day())
    }

    /// What a screen reader says after the title: the caption, how much was watched, and `未看` for a video never watched,
    /// joined with the language's own separator (look:F5).
    static func spokenValue(caption: String?, state: DriveWatchState?) -> String {
        let phase = state?.phase ?? .unwatched
        var parts: [String] = []
        if let caption, !caption.isEmpty { parts.append(caption) }
        switch phase {
        case .watched:
            parts.append(FL("已看完"))
        case .inProgress:
            if let fraction = progress(state), fraction > 0 {
                let percent = FlayerL10n.percent(min(fraction, 1))
                parts.append(FL("已看 \(percent)"))
            }
        case .unwatched:
            parts.append(FL("未看"))
        }
        return parts.joined(separator: FL("，"))
    }

    /// What a screen reader says after a folder's name: its caption (how many videos or folders it has) and whether all is watched, as far as that
    /// is known.
    static func spokenFolder(caption: String?, isFinished: Bool) -> String {
        [caption, isFinished ? FL("已看完") : nil].compactMap { $0 }.joined(separator: FL("，"))
    }

    /// What a screen reader says as the tile's label: appends the folder kind or failure chip title when present
    /// (joined with the language's own separator; `.noData` is omitted here because the warning caption already says it).
    static func spokenTitle(title: String, kind: DriveItemKind, chip: DrivePictureChip?) -> String? {
        if kind == .folder { return FL("\(verbatim: title)，文件夹") }
        guard let chip, kind == .video, chip != .noData else { return nil }
        return title + FL("，") + chip.title
    }

    /// What a screen reader says as a list row's label (joined with the language's own separator; `.noData` is spoken
    /// through the row's warning caption value so it is not announced twice).
    static func listSpokenLabel(title: String, displayFileName: String, kind: DriveItemKind, chip: DrivePictureChip?) -> String {
        if kind == .folder { return FL("\(verbatim: title)，文件夹") }
        var parts = [title]
        if kind.isMedia { parts.append(displayFileName) }
        if let chip, kind == .video, chip != .noData { parts.append(chip.title) }
        return parts.joined(separator: FL("，"))
    }

    /// The caption of a folder tile once the folder was opened in this session: the number of its videos, or of its folders where it holds only
    /// folders. Nothing before, and nothing for an empty one: the tile then says that it is a folder.
    static func folderCaption(videoCount: Int?, folderCount: Int = 0) -> String? {
        if let videoCount, videoCount > 0 { return videoCount == 1 ? FL("1 个视频") : FL("\(videoCount) 个视频") }
        return DriveFolderSummary(folders: folderCount).text
    }
}

/// Small status chip over a generated drive tile when a frame read ended without a frame (look:F7).
/// Plain generated tiles (frame reading off, audio/not-video, metered, waited too long) show no chip.
enum DrivePictureChip: Equatable, Sendable {
    case noData
    case timedOut
    case budgetExhausted
    case other

    init?(state: DrivePictureState?) {
        switch state {
        case .noData:
            self = .noData
        case .generated(.failed(let failure)):
            switch failure {
            case .noData: self = .noData
            case .timedOut: self = .timedOut
            case .budgetExhausted: self = .budgetExhausted
            case .unavailable: self = .other
            case .notVideo, .metered: return nil
            }
        default:
            return nil
        }
    }

    var symbol: String {
        switch self {
        case .noData: return "exclamationmark.icloud"
        case .timedOut: return "clock.badge.exclamationmark"
        case .budgetExhausted: return "gauge.with.needle"
        case .other: return "exclamationmark.circle"
        }
    }

    var title: String {
        switch self {
        case .noData: return FL("无数据")
        case .timedOut: return FL("超时")
        case .budgetExhausted: return FL("已达上限")
        case .other: return FL("读取失败", context: "drive picture")
        }
    }
}

/// What the trailing column of a list row shows.
enum DriveRowStatus: Equatable {
    case watched
    case inProgress(fraction: Double, remaining: String?)
    case unwatched

    init(_ state: DriveWatchState?) {
        switch state?.phase ?? .unwatched {
        case .watched: self = .watched
        case .inProgress:
            self = .inProgress(fraction: DriveItemText.progress(state) ?? 0,
                               remaining: DriveItemText.remainingSeconds(state).flatMap(HomeRules.remainingText(seconds:)))
        case .unwatched: self = .unwatched
        }
    }
}

// MARK: - Clicks

enum DriveClickAction: Equatable {
    case openFolder, openDetail, play, toggleSelection, extendSelection, loadSubtitle
    /// A subtitle file in the page host (no video to load it into): nothing happens, the tile's help says why.
    case nothing
}

enum DriveClickRule {
    /// A plain click opens a folder or a video's detail page; a double-click plays; ⌘-click toggles and ⇧-click extends the selection;
    /// a subtitle file loads into the open media (panel host) and does nothing in the page host. While no detail page exists a plain
    /// click on a video plays it (`hasDetailPage` is false until that page lands).
    static func action(kind: DriveItemKind, command: Bool, shift: Bool, clickCount: Int, hasDetailPage: Bool, mediaIsOpen: Bool) -> DriveClickAction {
        switch kind {
        case .folder: return .openFolder
        case .subtitle: return mediaIsOpen ? .loadSubtitle : .nothing
        case .video, .audio:
            if command { return .toggleSelection }
            if shift { return .extendSelection }
            if clickCount >= 2 { return .play }
            return hasDetailPage ? .openDetail : .play
        }
    }
}

// MARK: - Selection

/// The selected items of the current folder, by entry id. Only media entries are selectable.
struct DriveSelection: Equatable {
    private(set) var ids: Set<URL> = []
    /// The item a ⇧-click extends from: the one clicked last.
    private(set) var anchor: URL?

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    func contains(_ id: URL) -> Bool { ids.contains(id) }

    /// ⌘-click: into the selection, or out of it.
    mutating func toggle(_ id: URL) {
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        anchor = id
    }

    /// ⇧-click: everything between the anchor and `id` in the order shown (the filtered list), the anchor staying. Without a usable
    /// anchor it selects `id` alone.
    mutating func extend(to id: URL, in ordered: [URL]) {
        guard let anchor, let from = ordered.firstIndex(of: anchor), let to = ordered.firstIndex(of: id) else {
            ids = [id]; anchor = id
            return
        }
        ids = Set(ordered[min(from, to)...max(from, to)])
    }

    /// ⌘A: every selectable item shown.
    mutating func selectAll(_ ordered: [URL]) {
        ids = Set(ordered)
        anchor = ordered.last
    }

    mutating func clear() { ids = []; anchor = nil }

    /// Keeps only what is still listed (the folder reloaded, the filter changed).
    mutating func prune(keeping valid: Set<URL>) {
        ids.formIntersection(valid)
        if let anchor, !valid.contains(anchor) { self.anchor = nil }
    }

    /// The selected ids in the order shown.
    func ordered(in order: [URL]) -> [URL] { order.filter(ids.contains) }
}

// MARK: - Grid geometry

enum DriveGridMetrics {
    /// Narrowest tile; the grid is adaptive (spec 2.3). The spec says 196 and also that a 640 pt window shows 3 columns; 3 columns of 196 and
    /// two gaps of 16 are 620 pt, more than the 608 pt of content there, so the minimum is 192, which gives the 3 columns the sketch shows
    /// (and 4 at 1180 pt, 8 at 1920 pt). There is no widest tile: a row always reaches the right margin, under the switch.
    static let minimumTileWidth: CGFloat = 192
    static let spacing: CGFloat = FlayerSpace.lg
    static let rowSpacing: CGFloat = FlayerSpace.xl
    /// The list's small picture: 96 x 54, 80 x 45 in a narrow window.
    static let thumbnail = CGSize(width: 96, height: 54)
    static let thumbnailNarrow = CGSize(width: 80, height: 45)

    /// How many columns an adaptive grid with the minimum scaled by the text size puts into `contentWidth` (at least one).
    static func columnCount(contentWidth: CGFloat, textScale: CGFloat = 1) -> Int {
        let minimum = minimumTileWidth * max(textScale, 0.1)
        return max(1, Int(((contentWidth + spacing) / (minimum + spacing)).rounded(.down)))
    }

    static func thumbnailSize(narrow: Bool) -> CGSize { narrow ? thumbnailNarrow : thumbnail }

    /// The width of one tile's picture in a grid of this outer width.
    static func pictureWidth(gridWidth: CGFloat, textScale: CGFloat = 1) -> CGFloat { tileTitleWidth(gridWidth: gridWidth, textScale: textScale) }

    /// Effective outer width of the `LazyVGrid`: prefers the measured grid width (which reflects always-visible scroll
    /// bars or any narrower scroll content, t25-fix2:S2) and falls back to the viewport formula before the first layout pass.
    static func effectiveGridWidth(measuredGridWidth: CGFloat, viewportWidth: CGFloat, margin: CGFloat) -> CGFloat {
        if measuredGridWidth > 0 { return measuredGridWidth }
        return max(0, viewportWidth - margin * 2 + FlayerSpace.xs * 2)
    }

    /// The width available for one tile's title text inside the adaptive grid at its actual outer `gridWidth` and `textScale`.
    static func tileTitleWidth(gridWidth: CGFloat, textScale: CGFloat = 1) -> CGFloat {
        guard gridWidth > 0 else { return 0 }
        let columns = columnCount(contentWidth: gridWidth, textScale: textScale)
        let columnWidth = (gridWidth - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return max(0, columnWidth - FlayerSpace.xs * 2)
    }

    /// The width available for one tile's title text inside the adaptive grid at `viewportWidth`, `margin`, and `textScale`.
    static func tileTitleWidth(viewportWidth: CGFloat, margin: CGFloat, textScale: CGFloat = 1) -> CGFloat {
        tileTitleWidth(gridWidth: effectiveGridWidth(measuredGridWidth: 0, viewportWidth: viewportWidth, margin: margin), textScale: textScale)
    }

    /// Single-line widths of `titles` measured once in the real `.cardTitle` font at `textScale` so live window resizing
    /// can recompute per-row wrap decisions without re-measuring text on every frame (look:F1).
    static func titleWidths(titles: [String], textScale: CGFloat = 1) -> [CGFloat] {
        guard !titles.isEmpty else { return [] }
        let font = FlayerFit.nsFont(.cardTitle, scale: textScale)
        return titles.map { FlayerFit.textWidth(FlayerDisplayText.sanitized($0), font: font) }
    }

    /// Decides per grid row (chunked by `columns`) whether any title in that row wraps past one line at `titleWidth`,
    /// so rows with only one-line titles stay compact while rows containing a wrapping title keep aligned captions (look:F1).
    static func rowReservesSecondTitleLine(titleWidths: [CGFloat], columns: Int, titleWidth: CGFloat) -> [Bool] {
        guard !titleWidths.isEmpty else { return [] }
        let cols = max(1, columns)
        let rowCount = (titleWidths.count + cols - 1) / cols
        guard titleWidth > 0 else { return Array(repeating: false, count: rowCount) }
        var rows = Array(repeating: false, count: rowCount)
        for (index, width) in titleWidths.enumerated() where width > titleWidth {
            rows[index / cols] = true
        }
        return rows
    }

    /// Convenience per-row check measuring `titles` directly at `titleWidth` and `textScale`.
    static func rowReservesSecondTitleLine(titles: [String], columns: Int, titleWidth: CGFloat, textScale: CGFloat = 1) -> [Bool] {
        rowReservesSecondTitleLine(titleWidths: titleWidths(titles: titles, textScale: textScale), columns: columns, titleWidth: titleWidth)
    }

    /// True when any title in the shown folder wraps past one line at `titleWidth` and `textScale`, measured with the real `.cardTitle` font.
    static func needsTwoTitleLines(titles: [String], titleWidth: CGFloat, textScale: CGFloat = 1) -> Bool {
        guard titleWidth > 0, !titles.isEmpty else { return false }
        let font = FlayerFit.nsFont(.cardTitle, scale: textScale)
        for raw in titles {
            let display = FlayerDisplayText.sanitized(raw)
            if FlayerFit.textWidth(display, font: font) > titleWidth {
                return true
            }
        }
        return false
    }
}

// MARK: - The generated picture

/// What `DriveGeneratedTile` writes and which seed it takes its two colours from (spec 3.5).
enum DriveGeneratedLabel {
    private static let bracketPairs: [Character: Character] = [
        "[": "]", "(": ")", "{": "}",
        "【": "】", "（": "）", "「": "」", "『": "』", "〔": "〕", "《": "》",  // l10n-ignore: bracket delimiters, never shown
    ]
    private static let openBrackets: Set<Character> = Set(bracketPairs.keys)
    private static let closeBrackets: Set<Character> = Set(bracketPairs.values)
    private static let leadingSeparators: Set<Character> = [
        "-", "_", ".", "·", "–", "—", "―", "/", ":", "：", "|", " ", "\t",  // l10n-ignore: punctuation delimiters, never shown
    ]

    /// `第 3 集` for an episode; the full number as written when the stem is 1–4 ASCII digits (`01`, `004`, `2006`);
    /// a trailing number (1–5 digits after a separator, e.g. `Archive Clip 1201` -> `1201`) so generated tiles in an
    /// unrecognised folder remain distinguishable; otherwise the leading label after skipping leading bracket groups
    /// (balanced, nested, mixed, or unclosed) and separators, or for bracket-only names the first bracket segment that
    /// is not a season marker, episode marker or technical tag, or nil when none exists (tile shows its film glyph).
    /// Whenever a label would start with an ASCII digit, the whole 1–4 digit run is returned and a 5+ digit run is
    /// never cut to its first digit.
    static func text(title: String, episode: Int?) -> String? {
        if let episode { return FL("第 \(episode) 集") }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = pureNumberLabel(in: trimmed) { return number }
        let stripped = stripExtensionIfBracketOrNumber(trimmed)
        let remainder = skipLeadingBracketsAndSeparators(in: stripped)
        if !remainder.isEmpty {
            let remainderText = String(remainder)
            if let number = pureNumberLabel(in: remainderText) { return number }
            if let trailing = trailingNumber(in: remainderText) { return trailing }
            if !MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup(remainderText),
               let label = leadingLabel(in: remainder) {
                return label
            }
            return nil
        }
        // Bracket-only (including unbalanced, mixed, or nested brackets): inspect segments in order,
        // skipping season/episode markers and technical tags (including an unclosed leading bracket whose
        // first word is a technical tag, such as `(1080p Movie` or `[HEVC Show`, t25-fix2:N1).
        for inner in bracketGroupContents(in: stripped) {
            guard !MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup(inner) else { continue }
            if let firstToken = inner.split(whereSeparator: \.isWhitespace).first,
               firstToken.count < inner.count,
               MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup(String(firstToken)) {
                continue
            }
            if let label = leadingLabel(in: inner[...]) { return label }
        }
        return nil
    }

    private static func stripExtensionIfBracketOrNumber(_ text: String) -> String {
        let stem = DriveItemText.baseName(text)
        guard stem != text, let first = stem.first else { return text }
        let looksBracketed = openBrackets.contains(first) || (stem.last.map { closeBrackets.contains($0) } ?? false)
        let looksNumeric = stem.allSatisfy(isLabelNumber)
        guard looksBracketed || looksNumeric else { return text }
        let ext = text.dropFirst(stem.count + 1)
        guard ext.count <= 5, ext.contains(where: \.isLetter),
              ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return text }
        return stem
    }

    private static func bracketGroupContents(in text: String) -> [String] {
        var results: [String] = []
        var current = ""
        func flush() {
            let cleaned = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { results.append(cleaned) }
            current.removeAll(keepingCapacity: true)
        }
        for ch in text {
            if openBrackets.contains(ch) || closeBrackets.contains(ch) {
                flush()
            } else {
                current.append(ch)
            }
        }
        flush()
        return results
    }

    private static func pureNumberLabel(in text: String) -> String? {
        if (1...4).contains(text.count), text.allSatisfy(isLabelNumber) { return text }
        let stem = DriveItemText.baseName(text)
        if stem != text, (1...4).contains(stem.count), stem.allSatisfy(isLabelNumber) {
            let ext = text.dropFirst(stem.count + 1)
            if ext.count <= 5, ext.contains(where: \.isLetter), ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                return stem
            }
        }
        return nil
    }

    private static func skipLeadingBracketsAndSeparators(in text: String) -> Substring {
        var rest = text[...]
        while let first = rest.first {
            if first.isWhitespace || leadingSeparators.contains(first) || closeBrackets.contains(first) {
                rest = rest.dropFirst()
                continue
            }
            if let closer = bracketPairs[first] {
                var idx = rest.index(after: rest.startIndex)
                var depth = 1
                var mixedClose: String.Index?
                var matchedEnd: String.Index?
                while idx < rest.endIndex {
                    let ch = rest[idx]
                    if ch == first {
                        depth += 1
                    } else if ch == closer {
                        depth -= 1
                        if depth == 0 {
                            matchedEnd = rest.index(after: idx)
                            break
                        }
                    } else if mixedClose == nil, depth == 1, closeBrackets.contains(ch) {
                        mixedClose = rest.index(after: idx)
                    }
                    idx = rest.index(after: idx)
                }
                if let matchedEnd {
                    rest = rest[matchedEnd...]
                    continue
                }
                if let mixedClose {
                    rest = rest[mixedClose...]
                    continue
                }
                // Unclosed leading bracket group extends to the end so bracket-only inspection handles it.
                return rest[rest.endIndex...]
            }
            break
        }
        return rest
    }

    private static func leadingLabel(in text: Substring) -> String? {
        guard let start = text.firstIndex(where: isLabelCharacter) else { return nil }
        let ch = text[start]
        if isLabelNumber(ch) {
            let run = text[start...].prefix(while: isLabelNumber)
            return (1...4).contains(run.count) ? String(run) : nil
        }
        return String(ch).uppercased()
    }

    /// Decimal digits of any script (ASCII, full-width, ...). `Character.isNumber` is wider: it also accepts
    /// CJK numeral ideographs, circled numbers and fractions, which are letters of a title here, not a number run.
    private static func isLabelNumber(_ ch: Character) -> Bool {
        isLabelCharacter(ch) && ch.unicodeScalars.allSatisfy { $0.properties.numericType == .decimal }
    }

    private static func isLabelCharacter(_ ch: Character) -> Bool {
        if ch.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0x20E3 }) {
            return false
        }
        return ch.isLetter || ch.isNumber
    }

    private static func trailingNumber(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        var end = text.endIndex
        var start = end
        var count = 0
        while start > text.startIndex {
            let prev = text.index(before: start)
            let ch = text[prev]
            guard ch.isASCII, ch.isNumber else { break }
            start = prev
            count += 1
            if count > 5 { return nil }
        }
        guard count > 0, start > text.startIndex else { return nil }
        let sepIndex = text.index(before: start)
        let sep = text[sepIndex]
        guard sep == " " || sep == "_" || sep == "-" || sep == "." || sep == "#" else { return nil }
        guard text[..<sepIndex].contains(where: { !$0.isWhitespace }) else { return nil }
        return String(text[start..<end])
    }

    /// The series title, else the folder name: neighbours of one series share a ground, the next series gets another.
    static func seed(seriesTitle: String?, folderName: String) -> String {
        let series = seriesTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return series.isEmpty ? folderName : series
    }
}

// MARK: - Marking

enum DriveMarkRules {
    /// The marking controls are disabled with the help `记录播放历史已关闭，无法标记` while history is off.
    static func isEnabled(persistHistory: Bool) -> Bool { persistHistory }

    /// The entries a marking call acts on: the media entries among `entries`, in listing order.
    static func markable(_ entries: [NetworkShareEntry]) -> [NetworkShareEntry] { entries.filter { $0.kind == .media } }

    /// The title of the 显示 menu's marking item and what it does next: it follows the focused item (or the selection). Mixed states offer `已看`.
    static func menuTarget(states: [DriveWatchState.Phase]) -> (markWatched: Bool, isEnabled: Bool) {
        guard !states.isEmpty else { return (true, false) }
        return (!states.allSatisfy { $0 == .watched }, true)
    }
}

// MARK: - The picture of one tile

/// The decoded picture of a tile and its state, with the 250 ms rule of spec 3.2: a request is made only after the tile has stayed visible for
/// 250 ms; a tile that leaves before that makes none, and one that leaves while queued is dropped from the service's queue (cancelling the task
/// ends the stream, which the service takes for "left the screen"). The sleeper is injected, so tests wait for nothing.
@MainActor
final class DriveTilePicture: ObservableObject {
    static let visibleDelay: Duration = .milliseconds(250)

    @Published private(set) var state: DrivePictureState
    @Published private(set) var image: NSImage?
    let request: DrivePictureRequest

    private let service: any DrivePictureService
    private let sleep: (Duration) async throws -> Void
    private let decode: @MainActor (DrivePicture) async -> NSImage?
    private let isCurrent: @MainActor (DriveTilePicture) -> Bool
    private let changed: (DrivePictureState) -> Void
    /// The browser's slots in the service's queue (60): a tile past its stay-visible delay waits here when they are all taken.
    private let gate: DriveRequestGate?
    private var task: Task<Void, Never>?
    private var taskToken: UUID?
    private var isVisible = false
    /// A state that is final from the start (render fixtures): no request is ever made.
    private let isFixed: Bool

    init(request: DrivePictureRequest, service: any DrivePictureService, sleep: @escaping (Duration) async throws -> Void,
         decode: @escaping @MainActor (DrivePicture) async -> NSImage?, fixed: (state: DrivePictureState, image: NSImage?)? = nil,
         isCurrent: @escaping @MainActor (DriveTilePicture) -> Bool = { _ in true },
         changed: @escaping (DrivePictureState) -> Void = { _ in }, gate: DriveRequestGate? = nil) {
        self.isCurrent = isCurrent
        self.request = request; self.service = service; self.sleep = sleep; self.decode = decode; self.changed = changed; self.gate = gate
        if let fixed {
            state = fixed.state; image = fixed.image; isFixed = true
        } else {
            // A state the service already holds in memory shows at once: no loading flash for a tile that comes back.
            let cached = service.cachedState(for: request.identity)
            state = (cached?.isFinal == true ? cached : nil) ?? .loading
            isFixed = false
        }
    }

    deinit { task?.cancel() }

    var isRunning: Bool { task != nil }

    /// The tile came into view. A final state stays (re-taking its decoded image from the cache if it was dropped);
    /// a provisional state (`.loading` or `.generated(.waitedTooLong)`) adopts a final cached state if the background
    /// read finished while off screen, otherwise subscribes after the stay-visible delay.
    func appear() {
        guard isCurrent(self) else { return }
        isVisible = true
        guard task == nil, !isFixed else { return }
        let token = UUID()
        if state == .generated(.waitedTooLong),
           let cached = service.cachedState(for: request.identity), cached.isFinal {
            state = cached
            guard isCurrent(self) else { return }
            changed(cached)
        }
        if state.isFinal {
            if let failure = Self.countableFailure(in: state) {
                service.recordRememberedFailures([request.identity], known: [request.identity: failure])
            }
            if image == nil, case .picture(let picture) = state {
                taskToken = token
                task = Task { [weak self] in
                    guard let self else { return }
                    defer {
                        if self.taskToken == token {
                            self.task = nil
                            self.taskToken = nil
                        }
                    }
                    await self.show(picture, token: token)
                }
            }
            return
        }
        taskToken = token
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.taskToken == token {
                    self.task = nil
                    self.taskToken = nil
                }
            }
            do { try await self.sleep(Self.visibleDelay) } catch { return }
            // A sleeper that does not throw on cancellation must still not start a request for a tile that left.
            guard !Task.isCancelled, self.taskToken == token else { return }
            var holdsSlot = false
            if let gate = self.gate {
                do { try await gate.acquire() } catch { return }
                holdsSlot = true
            }
            defer { if holdsSlot { self.gate?.release() } }
            guard !Task.isCancelled, self.taskToken == token else { return }
            for await next in self.service.pictureStates(for: self.request) {
                if Task.isCancelled || self.taskToken != token { break }
                // live:F6: release the browser's request-gate slot once the provisional picture arrives so
                // >60 visible tiles do not leave the rest stuck waiting in `gate.acquire()` (the service's own
                // 60-entry queue bound still holds, and this tile stays subscribed for its real result).
                if next == .generated(.waitedTooLong), holdsSlot {
                    holdsSlot = false
                    self.gate?.release()
                }
                await self.receive(next, token: token)
            }
        }
    }

    /// The tile left the screen: the task is cancelled (which ends the stream and removes a queued request) and the decoded
    /// image is dropped so decoded memory stays bounded by the 96 MiB cache shared with media server posters.
    func disappear() {
        isVisible = false
        task?.cancel()
        task = nil
        taskToken = nil
        if !isFixed { image = nil }
    }

    /// The tiles have become wider: the picture is decoded again, and the present one stays until then.
    func sharpen() {
        guard isVisible, task == nil, !isFixed, image != nil, case .picture(let picture) = state else { return }
        let token = UUID()
        taskToken = token
        task = Task { [weak self] in
            guard let self else { return }
            let decoded = await self.decode(picture)
            guard self.taskToken == token else { return }
            if let decoded, self.isCurrent(self) { self.image = decoded }
            self.task = nil; self.taskToken = nil
        }
    }

    /// Forgets the final state and asks again (the folder's 重新读取画面); a tile that is on screen starts its request at once (after the delay).
    func reset() {
        guard !isFixed else { return }
        task?.cancel(); task = nil; taskToken = nil
        state = .loading; image = nil
        if isVisible { appear() }
    }

    /// True for the final states a read can be asked for again: the drive sent no data, or the read failed.
    var hasFailed: Bool {
        switch state {
        case .noData, .generated(.failed): return true
        default: return false
        }
    }

    /// The failure bucket a final tile state represents for the folder's failure footnote, or nil for healthy,
    /// provisional, audio/not-video, metered, or non-failure generated states.
    nonisolated static func countableFailure(in state: DrivePictureState) -> DrivePictureFailure? {
        switch state {
        case .noData: return .noData
        case .generated(.failed(let failure)):
            return (failure == .notVideo || failure == .metered) ? nil : failure
        default:
            return nil
        }
    }

    private func receive(_ next: DrivePictureState, token: UUID) async {
        // live:F4: never flicker back to `.loading` when re-subscribing to a tile already showing provisional generated.
        if next == .loading && state == .generated(.waitedTooLong) { return }
        if case .picture(let picture) = next { await show(picture, token: token) }
        guard !Task.isCancelled, taskToken == token, isCurrent(self) else { return }
        state = next
        if next.isFinal, isCurrent(self) { changed(next) }
    }

    private func show(_ picture: DrivePicture, token: UUID) async {
        let decoded = await decode(picture)
        guard !Task.isCancelled, taskToken == token, isCurrent(self) else { return }
        image = decoded
    }
}

/// Decides whether a folder tile's name is recognised as a media title and may be sent for an online backdrop lookup.
enum DriveFolderLookupRule {
    /// Only looks up folders that the parser recognised as a media title kind together with an explicit year or season.
    /// Plain personal folder names, leading `[Tag]` groups alone (release group), episode counts alone, provider IDs alone,
    /// and bare season folders without a title (`"Season 1"`, `"S01"`) return nil.
    static func query(forFolderName name: String, parents: [String]) -> DriveLookupQuery? {
        let parsed = MediaTitleParser.parse(name: name, isFolder: true, parents: parents)
        guard !parsed.title.isEmpty, parsed.year != nil || parsed.season != nil else { return nil }
        switch parsed.kind {
        case .homeVideo, .recording, .extra, .unknown:
            return nil
        case .seriesFolder, .episode, .special:
            return DriveLookupQuery(parsed: parsed, kind: .series)
        case .movie:
            let lookupKind: DriveLookupKind = parsed.season != nil ? .series : .film
            return DriveLookupQuery(parsed: parsed, kind: lookupKind)
        }
    }
}

/// The series backdrop of a visible folder tile (spec 2.3): obeys the same policy check, 250 ms stay-visible rule, shared
/// 60-request gate, cancel-on-disappear and 96 MiB decoded cache shared with media server posters as `DriveTilePicture`, and sends only a parsed title.
@MainActor
final class DriveFolderPicture: ObservableObject {
    @Published private(set) var image: NSImage?
    /// A picture may still come: nobody has said yet that there is none.
    @Published private(set) var isAwaited = false
    let query: DriveLookupQuery?

    private let lookup: any DriveOnlineLookup
    private let policy: () -> DrivePicturePolicy
    private let sleep: (Duration) async throws -> Void
    private let decode: @MainActor (_ cacheKey: String, _ data: Data) async -> NSImage?
    private let cachedImage: @MainActor (_ cacheKey: String) -> NSImage?
    private let gate: DriveRequestGate?
    private let isFixed: Bool
    private var task: Task<Void, Never>?
    private var taskToken: UUID?
    private(set) var isVisible = false
    private var resolvedRef: DriveArtworkRef?
    private var resolvedCacheKey: String?
    private var resolvedNoMatch = false

    init(query: DriveLookupQuery?, lookup: any DriveOnlineLookup, policy: @escaping () -> DrivePicturePolicy,
         sleep: @escaping (Duration) async throws -> Void,
         decode: @escaping @MainActor (_ cacheKey: String, _ data: Data) async -> NSImage?,
         cachedImage: @escaping @MainActor (_ cacheKey: String) -> NSImage? = { _ in nil },
         fixed: NSImage? = nil, awaitedForSnapshot: Bool = false, gate: DriveRequestGate? = nil) {
        self.query = query; self.lookup = lookup; self.policy = policy; self.sleep = sleep
        self.decode = decode; self.cachedImage = cachedImage; self.gate = gate
        if fixed != nil || awaitedForSnapshot {
            image = fixed; isAwaited = awaitedForSnapshot; isFixed = true
        } else {
            isFixed = false
        }
    }

    deinit { task?.cancel() }

    var isRunning: Bool { task != nil }

    func appear() {
        isVisible = true
        guard task == nil, !isFixed, image == nil else { return }
        if let cacheKey = resolvedCacheKey, let hit = cachedImage(cacheKey) {
            image = hit
            return
        }
        guard !resolvedNoMatch, let query else { return }
        let currentPolicy = policy()
        guard currentPolicy.allowsOnlineLookup else { return }
        let token = UUID()
        taskToken = token
        isAwaited = true
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.taskToken == token {
                    self.task = nil
                    self.taskToken = nil
                    self.isAwaited = false
                }
            }
            do { try await self.sleep(DriveTilePicture.visibleDelay) } catch { return }
            guard !Task.isCancelled, self.taskToken == token else { return }
            let latest = self.policy()
            guard latest.allowsOnlineLookup else { return }
            var holdsSlot = false
            if let gate = self.gate {
                do { try await gate.acquire() } catch { return }
                holdsSlot = true
            }
            defer { if holdsSlot { self.gate?.release() } }
            guard !Task.isCancelled, self.taskToken == token else { return }
            if let ref = self.resolvedRef, let cacheKey = self.resolvedCacheKey {
                if let hit = self.cachedImage(cacheKey) {
                    self.image = hit
                    return
                }
                guard let data = await self.lookup.imageData(ref, policy: latest) else { return }
                guard !Task.isCancelled, self.taskToken == token else { return }
                let decoded = await self.decode(cacheKey, data)
                guard !Task.isCancelled, self.taskToken == token else { return }
                self.image = decoded
                return
            }
            switch await self.lookup.lookup(query, policy: latest, includeDetails: false) {
            case .matched(let match):
                guard !Task.isCancelled, self.taskToken == token else { return }
                guard let ref = match.backdrop else { self.resolvedNoMatch = true; return }
                let cacheKey = "folder-backdrop:\(ref.provider):\(ref.id)"
                self.resolvedRef = ref
                self.resolvedCacheKey = cacheKey
                if let hit = self.cachedImage(cacheKey) {
                    self.image = hit
                    return
                }
                guard let data = await self.lookup.imageData(ref, policy: latest) else { return }
                guard !Task.isCancelled, self.taskToken == token else { return }
                let decoded = await self.decode(cacheKey, data)
                guard !Task.isCancelled, self.taskToken == token else { return }
                self.image = decoded
            case .noMatch, .unavailable:
                if self.taskToken == token { self.resolvedNoMatch = true }
            case .notAllowed:
                break
            }
        }
    }

    /// The tiles have become wider: the picture is decoded again from what is on this disk. The present one stays until then, and also where the file
    /// is gone: nobody waits for a picture that is there, so nothing is fetched for it.
    func sharpen() {
        guard isVisible, task == nil, !isFixed, image != nil, let ref = resolvedRef, let cacheKey = resolvedCacheKey else { return }
        let token = UUID(), policy = policy()
        guard policy.allowsOnlineLookup else { return }
        taskToken = token
        task = Task { [weak self] in
            // The tile may have left before this began.
            guard let self, self.taskToken == token else { return }
            if let hit = self.cachedImage(cacheKey) {
                self.image = hit
            } else if let data = await self.lookup.storedImageData(ref, policy: policy), self.taskToken == token,
                      let decoded = await self.decode(cacheKey, data), self.taskToken == token {
                self.image = decoded
            }
            if self.taskToken == token { self.task = nil; self.taskToken = nil }
        }
    }

    func disappear() {
        isVisible = false
        task?.cancel()
        task = nil
        taskToken = nil
        guard !isFixed else { return }
        isAwaited = false
        image = nil
    }

    func clearForPolicyChange() {
        guard !isFixed else { return }
        task?.cancel(); task = nil; taskToken = nil; isAwaited = false
        image = nil; resolvedRef = nil; resolvedCacheKey = nil; resolvedNoMatch = false
    }
}


// MARK: - Everything a tile or row shows, as plain values

/// What the page knows about a folder it has listed in this session (spec 2.3): how many videos it holds, whether all are watched, and how many
/// folders it holds.
struct DriveFolderFacts: Equatable {
    var videoCount: Int
    var allWatched: Bool
    var folderCount = 0
}

/// One item of the folder as the grid and the list draw it. Built by `make`; nothing here reads a clock or a file.
struct DriveItemData: Identifiable, Equatable {
    let entry: NetworkShareEntry
    let kind: DriveItemKind
    var title: String
    /// The caption under a grid tile (nil: none).
    var caption: String?
    /// Line 3 of a list row.
    var facts: String?
    var watch: DriveWatchState?
    var episode: Int?
    /// A folder whose videos are all watched.
    var folderAllWatched = false
    var id: URL { entry.id }

    var phase: DriveWatchState.Phase { watch?.phase ?? .unwatched }
    var progress: Double? { DriveItemText.progress(watch) }
    /// Sanitised raw entry file name for display, tooltips and accessibility (priv:N2).
    var displayFileName: String { FlayerDisplayText.displayName(entry.name) }
    /// The accent dot: a video or audio file never finished and not in progress.
    var showsUnwatchedDot: Bool { kind.isMedia && phase == .unwatched }
    var isFinished: Bool { kind == .folder ? folderAllWatched : (kind.isMedia && phase == .watched) }
    var isResumable: Bool { kind.isMedia && phase == .inProgress }
    var status: DriveRowStatus { DriveRowStatus(watch) }

    static func make(entry: NetworkShareEntry, episode: Int?, episodeTitle: String?, parsedEpisodeTitle: String? = nil, watch: DriveWatchState?, folder: DriveFolderFacts?) -> DriveItemData {
        let kind = DriveItemKind(entry)
        let safeName = FlayerDisplayText.displayName(entry.name)
        var item = DriveItemData(entry: entry, kind: kind, title: FlayerDisplayText.displayName(DriveItemText.baseName(entry.name)), watch: watch, episode: kind.isMedia ? episode : nil)
        switch kind {
        case .folder:
            item.title = safeName
            item.caption = DriveItemText.folderCaption(videoCount: folder?.videoCount, folderCount: folder?.folderCount ?? 0)
            item.folderAllWatched = folder?.allWatched ?? false
        case .subtitle:
            item.title = safeName
            item.caption = entry.size.map { FlayerFileFacts.size($0) }
        case .video, .audio:
            item.title = DriveItemText.title(name: entry.name, episode: kind == .video ? episode : nil, episodeTitle: episodeTitle,
                                             fallbackEpisodeTitle: kind == .video ? parsedEpisodeTitle : nil)
            item.caption = DriveItemText.caption(size: entry.size, state: watch)
            item.facts = DriveItemText.facts(size: entry.size, duration: watch?.duration, modified: entry.modified)
        }
        return item
    }
}

// MARK: - The generated picture's colours

enum DriveGeneratedGround {
    /// How much the ground is darkened with Increase Contrast (white text keeps at least 4.5:1).
    static let increasedContrastDarkening: CGFloat = 0.2

    /// The two colours of the diagonal gradient a seed gets: the poster palette of `GeneratedPosterRenderer`, darkened for Increase Contrast.
    static func colors(seed: String, increasedContrast: Bool) -> (top: NSColor, bottom: NSColor) {
        let ground = GeneratedPosterRenderer.groundColors(forSeed: seed)
        guard increasedContrast else { return ground }
        return (darkened(ground.top, by: increasedContrastDarkening), darkened(ground.bottom, by: increasedContrastDarkening))
    }

    static func darkened(_ color: NSColor, by amount: CGFloat) -> NSColor {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let keep = 1 - amount
        return NSColor(srgbRed: rgb.redComponent * keep, green: rgb.greenComponent * keep, blue: rgb.blueComponent * keep, alpha: rgb.alphaComponent)
    }

    /// WCAG relative luminance of an sRGB colour.
    static func luminance(_ color: NSColor) -> Double {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func channel(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(rgb.redComponent) + 0.7152 * channel(rgb.greenComponent) + 0.0722 * channel(rgb.blueComponent)
    }

    /// White text over `ground`.
    static func whiteContrast(over ground: NSColor) -> Double { 1.05 / (luminance(ground) + 0.05) }
}

// MARK: - Decoding a frame for a tile

enum DriveFrameDecoder {
    /// The pixel width a tile's picture is decoded at: enough at 2x for a tile of 280 pt. At the standard text size none is noticeably wider.
    static let pixelWidth = 560
    /// Large text leaves one or two columns, whose tiles are up to 592 pt wide.
    static let widePixelWidth = 1_184

    /// What a picture drawn this wide is decoded at. Up to a tenth above the usual size nobody sees a difference.
    static func pixelWidth(drawnAt width: CGFloat) -> Int { width * 2 > CGFloat(pixelWidth) * 1.1 ? widePixelWidth : pixelWidth }

    /// Offscreen snapshots only: the picture decoded at once.
    @MainActor static func snapshotImage(_ picture: DrivePicture) -> NSImage? {
        guard let decoded = decode(data: picture.imageData) else { return nil }
        return NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
    }

    /// A picture at most `pixelWidth` pixels on its long side; never enlarged.
    nonisolated static func decode(data: Data, pixelWidth: Int = DriveFrameDecoder.pixelWidth) -> DecodedPoster? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelWidth,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return DecodedPoster(image: image)
    }
}
