import CoreGraphics
import Foundation

// The title detail page as plain values: what each region says, in which order, and the arithmetic of its layout. The views
// (`TitleDetailView`, `TitleDetailRows`) only draw what is built here, so every rule below is tested without a window.

// MARK: - Layout

enum TitleDetailLayout {
    /// The card and the episode rows take their compact form under this inner width.
    static func isCompact(innerWidth: CGFloat) -> Bool { innerWidth < FlayerMetrics.detailCompactBreakpoint }

    /// Sections under the card are capped at 1100 and stay leading-aligned with the card.
    static func sectionWidth(innerWidth: CGFloat) -> CGFloat { min(innerWidth, FlayerMetrics.detailContentMaxWidth) }

    static func cardPadding(compact: Bool) -> CGFloat { compact ? FlayerMetrics.detailCardPaddingCompact : FlayerMetrics.homeHeroPadding }
    static func posterWidth(compact: Bool) -> CGFloat { compact ? FlayerMetrics.detailPosterCompact : FlayerMetrics.detailPoster }
    static func cardGap(compact: Bool) -> CGFloat { compact ? FlayerMetrics.detailCardPaddingCompact : FlayerMetrics.detailCardGap }

    /// Where the text column ends, measured from the card's leading edge: padding, poster, gap and the text (at most 640 wide).
    static func textColumnEnd(compact: Bool, cardWidth: CGFloat) -> CGFloat {
        let padding = cardPadding(compact: compact)
        let lead = padding + posterWidth(compact: compact) + cardGap(compact: compact)
        let room = max(cardWidth - lead - padding, 0)
        return min(lead + min(FlayerMetrics.detailTextMaxWidth, room), cardWidth)
    }

    /// The detail scrim, left to right, as (location 0...1, black opacity): 78 % at the left edge, 66 % up to the end of the text column,
    /// 30 % 120 pt further right, 45 % at the right edge.
    static func scrimStops(compact: Bool, cardWidth: CGFloat) -> [(location: Double, opacity: Double)] {
        guard cardWidth > 0 else { return [(0, FlayerMetrics.detailScrimEdgeOpacity), (1, FlayerMetrics.detailScrimTrailingOpacity)] }
        let textEnd = Double(textColumnEnd(compact: compact, cardWidth: cardWidth) / cardWidth)
        let far = min(Double((textColumnEnd(compact: compact, cardWidth: cardWidth) + FlayerMetrics.detailArtFadeLength) / cardWidth), 1)
        return [(0, FlayerMetrics.detailScrimEdgeOpacity), (textEnd, FlayerMetrics.detailScrimTextOpacity),
                (far, FlayerMetrics.detailScrimFarOpacity), (1, FlayerMetrics.detailScrimTrailingOpacity)]
    }

    /// The scrim's black at `x` (0...1 across the card), linear between the stops.
    static func scrimOpacity(at x: Double, in stops: [(location: Double, opacity: Double)]) -> Double {
        guard var previous = stops.first else { return 0 }
        if x <= previous.location { return previous.opacity }
        for stop in stops.dropFirst() {
            if x <= stop.location {
                let span = stop.location - previous.location
                return span <= 0 ? stop.opacity : previous.opacity + (stop.opacity - previous.opacity) * (x - previous.location) / span
            }
            previous = stop
        }
        return previous.opacity
    }

    /// The sharp backdrop's mask (locations 0...1): clear up to `detailArtClearFraction` of the card, opaque `detailArtFadeLength` further
    /// right. The picture may sit under the right part of the text column; the scrim (66 % black up to the end of the text column) carries
    /// the contrast there, which `TitleDetailPageTests` composites for the brightest pictures.
    static func artMaskStops(compact: Bool, cardWidth: CGFloat) -> (clearUntil: Double, opaqueFrom: Double) {
        guard cardWidth > 0 else { return (1, 1) }
        let clear = FlayerMetrics.detailArtClearFraction
        return (clear, min(clear + Double(FlayerMetrics.detailArtFadeLength / cardWidth), 1))
    }

    /// Whether the sharp backdrop is drawn at all: not when less than one fade length of it would show (it would read as a strip).
    static func showsSharpArt(compact: Bool, cardWidth: CGFloat) -> Bool {
        guard cardWidth > 0 else { return false }
        return cardWidth * CGFloat(1 - artMaskStops(compact: compact, cardWidth: cardWidth).clearUntil) >= FlayerMetrics.detailArtFadeLength
    }

    /// The top row carries the title and a compact play button once the card's own buttons have scrolled under it: `buttonsBottom` is
    /// the bottom edge of the card's button row measured from the top of the home column (the scroll view starts under the top row, so a
    /// caller measuring from the scroll view's own top adds `homeTopRowHeight`).
    static func showsStickyPlay(buttonsBottom: CGFloat) -> Bool { buttonsBottom < FlayerMetrics.homeTopRowHeight }

    /// Whether the cast row needs its chevron and trailing fade: its items are wider than the room.
    static func castOverflows(count: Int, itemWidth: CGFloat, available: CGFloat) -> Bool {
        guard count > 0 else { return false }
        return CGFloat(count) * itemWidth + CGFloat(count - 1) * FlayerMetrics.detailCastGap > available + 0.5
    }

    /// The columns of the details grid: three, two under 700.
    static func detailColumns(innerWidth: CGFloat) -> Int { innerWidth < 700 ? 2 : 3 }

    /// Rows of the episode list take their compact form under the same breakpoint as the card.
    static func stillSize(compact: Bool) -> CGSize { compact ? FlayerMetrics.detailStillCompact : FlayerMetrics.detailStill }
}

// MARK: - Text

enum TitleDetailFormat {
    /// "2 小时 8 分钟", "45 分钟", "2 小时". Nothing for zero or less.
    static func duration(minutes: Int) -> String? {
        guard minutes > 0 else { return nil }
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return FL("\(rest) 分钟") }
        return rest == 0 ? FL("\(hours) 小时") : FL("\(hours) 小时 \(rest) 分钟")
    }

    /// The same for seconds, rounded to whole minutes (at least one for anything over zero).
    static func duration(seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return duration(minutes: max(Int((seconds / 60).rounded()), 1))
    }

    static func year(of date: String?) -> Int? {
        guard let date, date.count >= 4, let year = Int(date.prefix(4)), year > 0 else { return nil }
        return year
    }

    /// A TMDB date ("2019-03-29") in the language in use; nil when it is not a date.
    static func date(_ text: String?, locale: Locale = FlayerL10n.locale) -> String? {
        guard let text, text.count >= 10 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = text.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .long
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    static func resolution(_ facts: TitleDetailTechnicalFacts) -> String? {
        facts.resolution.map { "\($0.width) × \($0.height)" }
    }

    /// The folder of a local file for display (the home folder as ~); nil for a file that is not local.
    static func folder(of url: URL) -> String? {
        guard url.isFileURL else { return nil }
        return (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
    }

    static func fileName(of url: URL) -> String {
        if url.isFileURL { return url.lastPathComponent }
        let leaf = (url.path as NSString).lastPathComponent
        if !leaf.isEmpty, leaf != "/" { return leaf }
        return url.host ?? url.absoluteString
    }

    static func displayFileName(of file: TitleDetailFile) -> String {
        if file.url.isFileURL { return file.url.lastPathComponent }
        let trimmed = file.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return fileName(of: file.url)
    }

    /// Secondary location shown under a Home file row: the folder for a local file, or the drive display name for a drive URL.
    static func secondaryLocation(of url: URL, drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> String? {
        if url.isFileURL { return folder(of: url) }
        guard let name = drives.displayName(of: url), !name.isEmpty else { return nil }
        return name
    }

    private static let bootVolumeName: String? = {
        guard let name = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName,
              !name.isEmpty else { return nil }
        return name
    }()

    /// Volume name of a local file without per-row disk I/O: extracts `/Volumes/<name>` directly,
    /// otherwise uses the cached startup volume name.
    static func defaultVolumeName(of url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let components = url.standardizedFileURL.pathComponents
        if components.count >= 3, components[0] == "/", components[1] == "Volumes", !components[2].isEmpty {
            return components[2]
        }
        return bootVolumeName
    }

    /// Human-readable source name for a copy (drive display name for a drive URL, volume name for a local file).
    static func sourceName(of url: URL, drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                           volumeName: (URL) -> String? = defaultVolumeName) -> String {
        if url.isFileURL {
            if let name = volumeName(url), !name.isEmpty { return name }
            return FL("本地文件")
        }
        if let label = drives.sourceLabel(for: url), !label.isEmpty { return label }
        return url.host ?? url.absoluteString
    }

    static func episodeLabel(_ file: TitleDetailFile) -> String? {
        guard let episode = file.episode else { return nil }
        if let end = file.episodeEnd, end != episode { return FL("第 \(episode)–\(end) 集") }
        return TitleDetailText.episode(episode)
    }

    static func isRange(_ file: TitleDetailFile) -> Bool {
        if let episode = file.episode, let end = file.episodeEnd { return end != episode }
        return false
    }

    static func count(_ number: Int) -> String { number == 1 ? FL("1 集") : FL("\(number) 集") }

    static func remaining(of file: TitleDetailFile) -> String? {
        guard file.isResumable, file.duration > 0 else { return nil }
        return HomeRules.remainingText(seconds: file.duration - file.resumePosition)
    }

    /// The badges of a file: resolution, codecs, container, track counts. A count that is nil is unknown, 0 is none.
    static func badges(_ file: TitleDetailFile, includesDuration: Bool = false, skipsUnknown: Bool = false) -> [String] {
        let facts = file.technical
        var badges: [String] = []
        if includesDuration, let text = duration(seconds: file.duration) { badges.append(text) }
        if let text = resolution(facts) { badges.append(text) }
        if let codec = facts.videoCodec, !codec.isEmpty { badges.append(codec) }
        if let codec = facts.audioCodec, !codec.isEmpty { badges.append(codec) }
        if let container = facts.container, !container.isEmpty { badges.append(container.uppercased()) }
        switch facts.audioTrackCount {
        case nil: if !skipsUnknown { badges.append(FL("音轨数未知")) }
        case 0?: badges.append(FL("无音轨"))
        case let count?: badges.append(FL("\(count) 条音轨"))
        }
        switch facts.subtitleTrackCount {
        case nil: if !skipsUnknown { badges.append(FL("字幕数未知")) }
        case 0?: badges.append(FL("无字幕"))
        case let count?: badges.append(FL("\(count) 条字幕"))
        }
        return badges
    }
}

// MARK: - Header card

enum TitleDetailCard {
    /// `电影 · 2021 · 2 小时 8 分钟`, `剧集 · 2019 · 2 季 · 每集约 45 分钟`, `剧集 · 4 集 · 共 3 小时 2 分钟`. A part that is unknown is left out.
    static func eyebrow(local: TitleDetailLocal, tmdb: TMDBTitleDetails?) -> String {
        var parts: [String] = []
        switch local.kind {
        case .film: parts.append(FL("电影"))
        case .series: parts.append(FL("剧集"))
        case .other: break
        }
        if let year = TitleDetailFormat.year(of: tmdb?.releaseDate) ?? local.year { parts.append(String(year)) }
        switch local.kind {
        case .series:
            let seasons = (tmdb?.seasons ?? []).filter { $0.seasonNumber > 0 }.count
            if seasons > 0 {
                parts.append(FL("\(seasons) 季"))
            } else if !local.files.isEmpty {
                parts.append(TitleDetailFormat.count(local.files.count))
            }
            if let runtime = tmdb?.runtimeMinutes, let text = TitleDetailFormat.duration(minutes: runtime) {
                parts.append(FL("每集约 \(text)"))
            } else if tmdb == nil, let text = TitleDetailFormat.duration(seconds: local.files.reduce(0) { $0 + $1.duration }) {
                parts.append(FL("共 \(text)"))
            }
        case .film, .other:
            if let runtime = tmdb?.runtimeMinutes, let text = TitleDetailFormat.duration(minutes: runtime) {
                parts.append(text)
            } else if let file = local.playbackFile, let text = TitleDetailFormat.duration(seconds: file.duration) {
                parts.append(text)
            }
        }
        return parts.joined(separator: " · ")
    }

    /// TMDB: up to three genres and `导演 X` (film) or `主创 X` (series). Without TMDB (or when it says none of that): the local facts,
    /// resolution, codecs and the folder.
    static func metaLine(local: TitleDetailLocal, tmdb: TMDBTitleDetails?,
                         drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> String {
        if let tmdb {
            var parts = tmdb.genres.prefix(3).map(\.name).filter { !$0.isEmpty }
            if local.kind == .series {
                if let name = tmdb.creators.first?.name, !name.isEmpty { parts.append(FL("主创 \(verbatim: name)")) }
            } else if let name = tmdb.directors.first?.name, !name.isEmpty {
                parts.append(FL("导演 \(verbatim: name)"))
            }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        return localFacts(local, drives: drives)
    }

    static func localFacts(_ local: TitleDetailLocal, drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> String {
        guard let file = local.playbackFile else { return "" }
        var parts: [String] = []
        if let text = TitleDetailFormat.resolution(file.technical) { parts.append(text) }
        if let codec = file.technical.videoCodec, !codec.isEmpty { parts.append(codec) }
        if let codec = file.technical.audioCodec, !codec.isEmpty { parts.append(codec) }
        if let folder = TitleDetailFormat.folder(of: file.url) {
            parts.append(FL("位于 \(verbatim: folder)"))
        } else if let driveName = drives.displayName(of: file.url), !driveName.isEmpty {
            parts.append(driveName)
        }
        return parts.joined(separator: " · ")
    }

    struct Hint: Equatable {
        var text: String
        /// The inline 匹配海报… button follows the text (no match found only).
        var offersMatch = false
    }

    /// What stands where the overview would: skeleton bars while TMDB loads, the overview, or one quiet line that says why there is none.
    enum OverviewArea: Equatable {
        case skeleton
        case overview(String)
        case hint(Hint)
        case none
    }

    static func overviewArea(_ state: TitleDetailEnrichment<TMDBTitleDetails>) -> OverviewArea {
        switch state {
        case .loading: return .skeleton
        case .ready(let details, _):
            let text = details.overview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? .none : .overview(text)
        case .unavailable: return .hint(Hint(text: TitleDetailText.unavailable))
        case .none(.noMatch): return .hint(Hint(text: TitleDetailText.noMatch, offersMatch: true))
        case .none(.matchingOff): return .hint(Hint(text: TitleDetailText.matchingOff))
        case .none(.historyOff), .none(.isolated): return .hint(Hint(text: state.message ?? TitleDetailText.unavailable))
        }
    }

    /// The stale / refreshing chip under the overview.
    static func freshnessChip(_ state: TitleDetailEnrichment<TMDBTitleDetails>) -> String? {
        if case .ready(_, let freshness) = state, freshness != .fresh { return state.message }
        return nil
    }

    struct Resume: Equatable {
        var fraction: Double
        var caption: String
    }

    /// The bar and the caption under the overview, only when the playback file can be resumed: film `剩余 46 分钟`, series `第 1 季 · 第 4 集 · 剩余 18 分钟`.
    static func resume(local: TitleDetailLocal) -> Resume? {
        guard let file = local.playbackFile, file.isResumable else { return nil }
        var parts: [String] = []
        if local.kind == .series {
            if let season = file.season, season > 0 { parts.append(TitleDetailText.season(season)) }
            if let label = TitleDetailFormat.episodeLabel(file) { parts.append(label) }
        }
        if let remaining = TitleDetailFormat.remaining(of: file) { parts.append(remaining) }
        guard !parts.isEmpty || file.duration > 0 else { return nil }
        return Resume(fraction: file.duration > 0 ? min(file.resumePosition / file.duration, 1) : 0, caption: parts.joined(separator: " · "))
    }

    struct Primary: Equatable {
        var title: String
        var symbol: String
        var isEnabled: Bool
        /// 从头播放 is shown (the playback file has something to resume).
        var showsFromStart: Bool
        var fileIsMissing: Bool
    }

    /// 继续播放 when the playback file can be resumed, otherwise 播放; both buttons are off when that file is missing.
    static func primary(local: TitleDetailLocal, missing: Set<Int64>) -> Primary {
        let resumable = local.playbackFile?.isResumable == true
        let missingFile = local.playbackFile.map { missing.contains($0.id) } ?? false
        return Primary(title: resumable ? TitleDetailText.resume : FL("播放"), symbol: "play.fill",
                       isEnabled: local.playbackFile != nil && !missingFile, showsFromStart: resumable, fileIsMissing: missingFile)
    }

    /// A drive item (drive-browser spec 5.2): the primary button plays the clicked file and names its episode, `播放 第 3 集`, `继续播放 第 3 集`,
    /// or just `播放` / `继续播放`. A drive file is never "missing" (its absence is the listing's business).
    static func drivePrimary(local: TitleDetailLocal) -> Primary {
        let file = local.playbackFile
        let resumable = file?.isResumable == true
        let episode = local.kind == .series ? file.flatMap { TitleDetailFormat.episodeLabel($0) } : nil
        let title: String
        switch (resumable, episode) {
        case (true, let episode?): title = FL("继续播放 \(verbatim: episode)")
        case (false, let episode?): title = FL("播放 \(verbatim: episode)")
        case (true, nil): title = TitleDetailText.resume
        case (false, nil): title = FL("播放")
        }
        return Primary(title: title, symbol: "play.fill", isEnabled: file != nil, showsFromStart: resumable, fileIsMissing: false)
    }

    /// `夸克网盘 · 剧集 · 2007`: the drive's name, the kind (`剧集` / `电影` / `视频`) and the year when known.
    static func driveEyebrow(driveName: String, local: TitleDetailLocal, tmdb: TMDBTitleDetails?) -> String {
        var parts = [driveName]
        switch local.kind {
        case .series: parts.append(FL("剧集", context: "series"))
        case .film: parts.append(FL("电影"))
        case .other: parts.append(FL("视频"))
        }
        if let year = TitleDetailFormat.year(of: tmdb?.releaseDate) ?? local.year { parts.append(String(year)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - Cast and details

enum TitleDetailCast {
    struct Item: Identifiable, Equatable {
        var id: Int
        var name: String
        var role: String?
        var profile: TMDBDetailImage?
        var initial: String
    }

    static let maximum = 12

    /// At most twelve people, in TMDB's order; none without a name. `饰 %@` is the role line.
    static func items(_ tmdb: TMDBTitleDetails?) -> [Item] {
        guard let tmdb else { return [] }
        return tmdb.cast.filter { !$0.name.isEmpty }.prefix(maximum).enumerated().map { index, member in
            let role = member.character?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Item(id: index, name: member.name, role: role.isEmpty ? nil : FL("饰 \(verbatim: role)"), profile: member.profile,
                        initial: member.name.first.map { String($0) } ?? "")
        }
    }

    static func countText(_ count: Int) -> String { FL("\(count) 人") }
}

enum TitleDetailInfo {
    /// The rows of 详细信息, each only when TMDB gave it: 原名 (only when it differs from the title shown), 上映日期 / 首播日期, 片长 (film),
    /// 类型, 导演 / 主创, 制片国家或地区.
    static func rows(local: TitleDetailLocal, tmdb: TMDBTitleDetails?, locale: Locale = FlayerL10n.locale) -> [(label: String, value: String)] {
        guard let tmdb else { return [] }
        var rows: [(String, String)] = []
        let shown = (tmdb.title ?? local.displayTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        if let original = tmdb.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !original.isEmpty, original != shown {
            rows.append((FL("原名"), original))
        }
        if let date = TitleDetailFormat.date(tmdb.releaseDate, locale: locale) {
            rows.append((local.kind == .series ? FL("首播日期") : FL("上映日期"), date))
        }
        if local.kind != .series, let runtime = tmdb.runtimeMinutes, let text = TitleDetailFormat.duration(minutes: runtime) {
            rows.append((FL("片长"), text))
        }
        let genres = tmdb.genres.map(\.name).filter { !$0.isEmpty }
        if !genres.isEmpty { rows.append((FL("类型"), genres.joined(separator: " · "))) }
        let makers = (local.kind == .series ? tmdb.creators : tmdb.directors).map(\.name).filter { !$0.isEmpty }
        if !makers.isEmpty { rows.append((local.kind == .series ? FL("主创") : FL("导演"), makers.joined(separator: " · "))) }
        let countries = tmdb.productionCountries.compactMap { $0.name?.isEmpty == false ? $0.name : $0.code }.filter { !$0.isEmpty }
        if !countries.isEmpty { rows.append((FL("制片国家或地区"), countries.joined(separator: " · "))) }
        return rows
    }
}

// MARK: - Files

enum TitleDetailFiles {
    struct Row: Identifiable, Equatable {
        var id: Int64
        var name: String
        var folder: String?
        var badges: [String]
        var isMissing: Bool
        var canReveal: Bool
        var isPinned = false
        var isDrive = false
        var isWatched = false
        var canRemoveFromRecent = false
    }

    static func rows(local: TitleDetailLocal, missing: Set<Int64>,
                     drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> [Row] {
        local.files.map { file in
            let hasLibraryState = !file.allMediaIDs.isEmpty || file.watched || file.isResumable || file.lastPlayed != nil
            return Row(id: file.id, name: local.isDrive ? file.title : TitleDetailFormat.displayFileName(of: file),
                       folder: local.isDrive ? nil : TitleDetailFormat.secondaryLocation(of: file.url, drives: drives),
                       badges: TitleDetailFormat.badges(file, skipsUnknown: true), isMissing: missing.contains(file.id),
                       canReveal: !local.isDrive && file.url.isFileURL && !missing.contains(file.id),
                       isPinned: local.pinnedFileID == file.id, isDrive: local.isDrive, isWatched: file.watched && !file.isResumable,
                       canRemoveFromRecent: !local.isDrive && hasLibraryState)
        }
    }

    /// 文件 shows with a count only when there is more than one.
    static func countText(_ count: Int) -> String? { count > 1 ? FL("\(count) 个") : nil }

    /// `找不到文件 · 原位置 <folder>`.
    static func missingLine(folder: String?) -> String {
        guard let folder else { return FL("找不到文件") }
        return FL("找不到文件") + " · " + FL("原位置 \(verbatim: folder)")
    }
}

// MARK: - Row menu

/// The entries of the context menu of an episode or file row, in order. The menu key opens the same list.
enum TitleDetailRowMenu {
    struct Alternate: Hashable, Sendable {
        var url: URL
        var label: String
    }

    enum Entry: Hashable {
        case play
        case playFromStart
        case playAlternate(url: URL, label: String)
        case reveal
        case markWatched
        case markUnwatched
        case removeFromRecent
        case copyName
    }

    /// Nothing for a file that is missing (unless alternate copies or library removal apply).
    /// 从头播放 is offered when `offersFromStart`; the Finder entry when the file can be revealed.
    /// `marking` adds 标记为已看 / 标记为未看 (and 拷贝文件名 when `includesCopyName` is true).
    static func entries(isMissing: Bool, offersFromStart: Bool, canReveal: Bool, marking: Marking? = nil,
                        alternates: [Alternate] = [], canRemoveFromRecent: Bool = false) -> [Entry] {
        var entries: [Entry] = []
        if !isMissing {
            entries.append(.play)
            if offersFromStart { entries.append(.playFromStart) }
        }
        for alternate in alternates {
            entries.append(.playAlternate(url: alternate.url, label: alternate.label))
        }
        if !isMissing, canReveal { entries.append(.reveal) }
        if !isMissing || !alternates.isEmpty, let marking {
            entries.append(marking.isWatched ? .markUnwatched : .markWatched)
            if marking.includesCopyName { entries.append(.copyName) }
        }
        if canRemoveFromRecent {
            entries.append(.removeFromRecent)
        }
        return entries
    }

    static func isMarking(_ entry: Entry) -> Bool { entry == .markWatched || entry == .markUnwatched }

    /// What the marking entry needs to know: whether the file reads as watched now.
    struct Marking: Equatable {
        var isWatched: Bool
        var includesCopyName = true
    }

    static func title(of entry: Entry) -> String {
        switch entry {
        case .play: return FL("播放")
        case .playFromStart: return TitleDetailText.playFromStart
        case .playAlternate(_, let label): return FL("从 \(verbatim: label) 播放")
        case .reveal: return FL("在访达中显示")
        case .markWatched: return FL("标记为已看")
        case .markUnwatched: return FL("标记为未看")
        case .removeFromRecent: return FL("从最近播放中移除")
        case .copyName: return FL("拷贝文件名")
        }
    }
}

// MARK: - Episodes

enum TitleDetailEpisodes {
    struct SeasonOption: Identifiable, Hashable {
        var id: TitleDetailSeason.ID
        var title: String
    }

    enum OverviewLine: Equatable {
        case text(String)
        /// 暂无本集简介: TMDB is ready and the season has data, but not for this episode.
        case placeholder
        case none
    }

    enum Status: Equatable {
        case watched
        case remaining(String)
        case none
    }

    struct Row: Identifiable, Equatable {
        var id: Int64
        var fileID: Int64 { id }
        var title: String
        var caption: String
        var badges: [String]
        var overview: OverviewLine
        var still: TMDBDetailImage?
        var localFrame: URL?
        var progress: Double?
        var status: Status
        var isNextUp: Bool
        var isMissing: Bool
        var isResumable: Bool
        var canReveal: Bool
        var folder: String?
        var accessibilityLabel: String
        var accessibilityValue: String
        /// A drive page: the file the page was opened on has the selection outline; the menu has the drive's entries.
        var isPinned = false
        var isDrive = false
        var isWatched = false
        /// Position in the episode group (used as ascending request order on drive detail pages).
        var order = 0
        /// Alternate copies of the same episode on other drives or volumes (Home pages only).
        var alternates: [TitleDetailRowMenu.Alternate] = []
        /// Whether this Home row has a library record that can be removed from recent.
        var canRemoveFromRecent = false
    }

    static func seasonID(of file: TitleDetailFile) -> TitleDetailSeason.ID {
        if file.isSpecialGroupMember { return .specials }
        if let season = file.season, season > 0 { return .numbered(season) }
        return .unnumbered
    }

    static func title(for id: TitleDetailSeason.ID) -> String {
        switch id {
        case .specials: return TitleDetailText.specials
        case .numbered(let number): return TitleDetailText.season(number)
        case .unnumbered: return TitleDetailText.unnumbered
        }
    }

    /// The picker's segments, in the page's own order (specials, numbered seasons, unnumbered). Empty when there is one group or none.
    static func options(_ local: TitleDetailLocal) -> [SeasonOption] {
        guard local.seasons.count > 1 else { return [] }
        return local.seasons.map { SeasonOption(id: $0.id, title: title(for: $0.id)) }
    }

    /// The season of the playback file, else of the next-up file, else the first numbered season, else the first group.
    static func initialSeason(_ local: TitleDetailLocal) -> TitleDetailSeason.ID? {
        let ids = Set(local.seasons.map(\.id))
        if let file = local.playbackFile, ids.contains(seasonID(of: file)) { return seasonID(of: file) }
        if let file = local.nextUp, ids.contains(seasonID(of: file)) { return seasonID(of: file) }
        if let numbered = local.seasons.first(where: { if case .numbered = $0.id { return true } else { return false } }) { return numbered.id }
        return local.seasons.first?.id
    }

    /// The summary line under the header: `第 1 季 · 10 集 · 已看 3 集 · 2019`.
    static func summary(group: TitleDetailSeason, local: TitleDetailLocal, tmdbSeason: TMDBTitleDetails.SeasonCount?, showsSeasonName: Bool) -> String {
        var parts: [String] = []
        if showsSeasonName { parts.append(title(for: group.id)) }
        let total = max(tmdbSeason?.episodes ?? 0, group.episodes.count)
        parts.append(TitleDetailFormat.count(total))
        let watched = group.episodes.filter { $0.watched }.count
        if watched > 0 { parts.append(FL("已看 \(watched) 集")) }
        if let year = tmdbSeason?.year { parts.append(String(year)) }
        return parts.joined(separator: " · ")
    }

    /// Where an episode number of the unnumbered group sits in TMDB. Most anime releases name episodes without a season
    /// (`[Group][Title][01]`): the number is taken as season 1 when that season has it, else counted on across the regular seasons in
    /// order (absolute numbering). A season whose episode count TMDB does not give takes every number that reaches it. nil when the
    /// title has no regular season (a film) or the number lies beyond the last one.
    static func tmdbPosition(ofUnnumbered episode: Int, seasons: [TMDBSeasonSummary]) -> (season: Int, episode: Int)? {
        guard episode > 0 else { return nil }
        let regular = seasons.filter { $0.seasonNumber > 0 }.sorted { $0.seasonNumber < $1.seasonNumber }
        var remaining = episode
        for season in regular {
            guard let count = season.episodeCount, count > 0 else { return (season.seasonNumber, remaining) }
            if remaining <= count { return (season.seasonNumber, remaining) }
            remaining -= count
        }
        return nil
    }

    /// The TMDB seasons the unnumbered group's episodes fall in (each asked for once).
    static func tmdbSeasons(forUnnumbered group: TitleDetailSeason, seasons: [TMDBSeasonSummary]) -> [Int] {
        guard group.id == .unnumbered else { return [] }
        let numbers = group.episodes.flatMap { file in [file.episode, file.episodeEnd].compactMap { $0 } }
        return Array(Set(numbers.compactMap { tmdbPosition(ofUnnumbered: $0, seasons: seasons)?.season })).sorted()
    }

    /// One row per file of the group. TMDB data (name, overview, air date, runtime, still) is joined by episode number when the season's
    /// data is there; a row without a TMDB entry stays local (file name and badges).
    ///
    /// The unnumbered group (file names without a season) is joined through `tmdbPosition(ofUnnumbered:seasons:)` with the seasons in
    /// `unnumberedSeasons`, when the caller passes TMDB's season list.
    static func rows(group: TitleDetailSeason, local: TitleDetailLocal, season: TMDBSeasonDetails?, tmdbReady: Bool, missing: Set<Int64>,
                     unnumberedSeasons: [Int: TMDBSeasonDetails] = [:], tmdbSeasons: [TMDBSeasonSummary] = [],
                     locale: Locale = FlayerL10n.locale, driveFacts: (Int64) -> String? = { _ in nil },
                     drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                     volumeName: (URL) -> String? = TitleDetailFormat.defaultVolumeName) -> [Row] {
        let numberedGroup = group.seasonNumber != nil
        let unnumberedJoin = group.id == .unnumbered && !tmdbSeasons.isEmpty
        /// The TMDB season data an episode number of this group is looked up in, and its number there.
        func place(_ number: Int) -> (data: TMDBSeasonDetails?, episode: Int)? {
            if numberedGroup { return (season, number) }
            guard unnumberedJoin, let position = tmdbPosition(ofUnnumbered: number, seasons: tmdbSeasons) else { return nil }
            return (unnumberedSeasons[position.season], position.episode)
        }
        func lookup(_ number: Int) -> TMDBEpisodeDetails? {
            guard let place = place(number) else { return nil }
            return place.data?.episodes.first { $0.number == place.episode }
        }
        return group.episodes.enumerated().map { index, file in
            let remote = file.episode.flatMap(lookup)
            let hasSeasonData = file.episode.flatMap(place)?.data != nil
            let isMissing = missing.contains(file.id)
            let label = TitleDetailFormat.episodeLabel(file)
            let range = TitleDetailFormat.isRange(file)
            let driveName = (!local.isDrive && !file.url.isFileURL) ? drives.displayName(of: file.url).flatMap { $0.isEmpty ? nil : $0 } : nil
            let alternates: [TitleDetailRowMenu.Alternate] = local.isDrive ? [] : file.alternateSources.map { alt in
                TitleDetailRowMenu.Alternate(
                    url: alt.url,
                    label: TitleDetailFormat.sourceName(of: alt.url, drives: drives, volumeName: volumeName)
                )
            }
            var seenAlternateNames = Set<String>()
            let alternateNames = alternates.map(\.label).filter { !$0.isEmpty && seenAlternateNames.insert($0).inserted }
            let alsoOnText: String? = alternateNames.isEmpty ? nil : FL("另存于 \(verbatim: alternateNames.joined(separator: ", "))")
            var remoteNames: [String] = []
            if let remote {
                remoteNames = [remote.name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if range, let last = file.episodeEnd, let end = lookup(last),
                   let name = end.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, !remoteNames.contains(name) {
                    remoteNames.append(name)
                }
            }
            let rowTitle: String
            if let label {
                let localName = file.episodeTitle.map(FlayerDisplayText.sanitized)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if !remoteNames.isEmpty {
                    rowTitle = label + " · " + remoteNames.joined(separator: " / ")
                } else if let localName, !localName.isEmpty {
                    rowTitle = label + " · " + localName
                } else {
                    rowTitle = label
                }
            } else {
                rowTitle = file.title.isEmpty ? TitleDetailFormat.fileName(of: file.url) : file.title
            }
            var caption: String
            var badges: [String] = []
            if let remote {
                if local.isDrive, let facts = driveFacts(file.id), !facts.isEmpty {
                    caption = range ? facts + " · " + FL("一个文件") : facts
                } else {
                    var parts: [String] = []
                    let runtime = range ? TitleDetailFormat.duration(seconds: file.duration) : (remote.runtimeMinutes.flatMap { TitleDetailFormat.duration(minutes: $0) } ?? TitleDetailFormat.duration(seconds: file.duration))
                    if let runtime { parts.append(runtime) }
                    if let date = TitleDetailFormat.date(remote.airDate, locale: locale) { parts.append(date) }
                    if range { parts.append(FL("一个文件")) }
                    if let resolution = TitleDetailFormat.resolution(file.technical) { parts.append(resolution) }
                    if let driveName { parts.append(driveName) }
                    if let alsoOnText { parts.append(alsoOnText) }
                    caption = parts.joined(separator: " · ")
                    if caption.isEmpty, local.isDrive { caption = file.title }
                }
            } else {
                let baseName = local.isDrive ? file.title : TitleDetailFormat.displayFileName(of: file)
                caption = [baseName, driveName, alsoOnText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                badges = TitleDetailFormat.badges(file, includesDuration: true, skipsUnknown: true)
            }
            let overview: OverviewLine
            if let text = remote?.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                overview = .text(text)
            } else if tmdbReady, hasSeasonData, !local.isDrive {
                overview = .placeholder
            } else {
                overview = .none
            }
            let remaining = TitleDetailFormat.remaining(of: file)
            let status: Status = file.watched && !file.isResumable ? .watched : (remaining.map(Status.remaining) ?? .none)
            // A drive page marks the clicked file with an outline instead of 接着看.
            let nextUp = !local.isDrive && local.nextUp?.id == file.id
            var value: [String] = []
            if isMissing {
                value.append(FL("找不到文件"))
            } else if status == .watched {
                value.append(FL("已看完"))
            } else if file.isResumable, file.duration > 0 {
                value.append(FL("已看 \(FlayerL10n.percent(min(file.resumePosition / file.duration, 1)))"))
                if let remaining { value.append(remaining) }
            }
            let spoken = rowTitle.replacingOccurrences(of: " · ", with: ", ")
            let hasLibraryState = !file.allMediaIDs.isEmpty || file.watched || file.isResumable || file.lastPlayed != nil
            return Row(id: file.id, title: rowTitle, caption: caption, badges: badges, overview: overview, still: remote?.still,
                       localFrame: file.frameThumbnailFile, progress: file.isResumable && file.duration > 0 ? min(file.resumePosition / file.duration, 1) : nil,
                       status: status, isNextUp: nextUp, isMissing: isMissing, isResumable: file.isResumable,
                       canReveal: !local.isDrive && file.url.isFileURL && !isMissing,
                       folder: local.isDrive ? nil : TitleDetailFormat.secondaryLocation(of: file.url, drives: drives),
                       accessibilityLabel: nextUp ? TitleDetailText.nextUp + ", " + spoken : spoken, accessibilityValue: value.joined(separator: ", "),
                       isPinned: local.pinnedFileID == file.id, isDrive: local.isDrive, isWatched: status == .watched, order: index,
                       alternates: alternates, canRemoveFromRecent: !local.isDrive && hasLibraryState)
        }
    }

    /// The label of a row's play button: `播放 第 5 集`.
    static func playLabel(for row: Row) -> String { FL("播放 \(verbatim: row.title.components(separatedBy: " · ").first ?? row.title)") }
}

extension TMDBTitleDetails {
    /// What the page needs of a season summary: the number of episodes and the year of the first air date.
    struct SeasonCount: Equatable {
        var episodes: Int
        var year: Int?
    }

    func seasonCount(_ number: Int) -> SeasonCount? {
        seasons.first { $0.seasonNumber == number }.map { SeasonCount(episodes: $0.episodeCount ?? 0, year: TitleDetailFormat.year(of: $0.airDate)) }
    }
}
