import CoreGraphics
import Foundation
import os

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

    /// Where the text column ends, measured from the card's leading edge: padding, poster, gap and the text (at most 520 wide).
    static func textColumnEnd(compact: Bool, cardWidth: CGFloat) -> CGFloat {
        let padding = cardPadding(compact: compact)
        let lead = padding + posterWidth(compact: compact) + cardGap(compact: compact)
        let room = max(cardWidth - lead - padding, 0)
        return min(lead + min(FlayerMetrics.detailHeroTextMaxWidth, room), cardWidth)
    }

    /// Protect the last text pixel even on narrow cards. Beyond it, both fade phases
    /// grow with the actual room so the coincident stops never jump.
    static func scrimStops(compact: Bool, cardWidth: CGFloat) -> [(location: Double, opacity: Double)] {
        let edge = FlayerMetrics.detailScrimEdgeOpacity, text = FlayerMetrics.detailScrimTextOpacity
        guard cardWidth > 0 else { return [(0, edge), (1, text), (1, text), (1, text)] }
        let end = textColumnEnd(compact: compact, cardWidth: cardWidth)
        let span = FlayerMetrics.detailArtFadeLength
        let phases = Double(max(cardWidth - end, 0) / span)
        let far = text - (text - FlayerMetrics.detailScrimFarOpacity) * min(phases, 1)
        let right = far + max(FlayerMetrics.detailScrimTrailingOpacity - far, 0) * min(max(phases - 1, 0), 1)
        return [(0, edge), (Double(end / cardWidth), text),
                (Double(min(end + span, cardWidth) / cardWidth), far), (1, right)]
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

    /// Ground the bar on the first scroll; sticky content has its own, later threshold.
    static func groundsTopBar(scrolled: Bool, sticky: Bool, fixtureScrolled: Bool) -> Bool {
        scrolled || sticky || fixtureScrolled
    }

    /// Pinning identifies the playback target even when a lone file needs no visual marker.
    static func marksOpenedFile(isPinned: Bool, fileCount: Int) -> Bool { isPinned && fileCount > 1 }

    static func castLeadingInset(itemWidth: CGFloat) -> CGFloat {
        max(0, (itemWidth - FlayerMetrics.detailCastAvatar) / 2)
    }

    /// Outset applied to both the cast row and its loading placeholder: at most `horizontalMargin - FlayerSpace.sm`
    /// so the first name keeps at least `FlayerSpace.sm` from the panel edge in overlays without moving the page layout.
    static func castLeadingOutset(itemWidth: CGFloat, horizontalMargin: CGFloat) -> CGFloat {
        min(max(0, horizontalMargin - FlayerSpace.sm), castLeadingInset(itemWidth: itemWidth))
    }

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

    private static let dateCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    // Episode rows share formatters by locale. Keep mutable formatters inside the lock.
    private static let dateFormatters = OSAllocatedUnfairLock(initialState: [Locale: DateFormatter]())

    /// A TMDB date ("2019-03-29") in the language in use; nil when it is not a date.
    static func date(_ text: String?, locale: Locale = FlayerL10n.locale) -> String? {
        guard let text, text.count >= 10 else { return nil }
        let parts = text.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = dateCalendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return dateFormatters.withLock { formatters in
            if let cached = formatters[locale] { return cached.string(from: date) }
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = dateCalendar
            formatter.timeZone = dateCalendar.timeZone
            formatter.dateStyle = .long
            formatter.timeStyle = .none
            formatters[locale] = formatter
            return formatter.string(from: date)
        }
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
        if let episode = file.episode {
            if let end = file.episodeEnd, end != episode { return FL("第 \(episode)–\(end) 集") }
            return TitleDetailText.episode(episode)
        }
        if let fractional = file.fractionalEpisode, !fractional.isEmpty {
            return FL("第 \(verbatim: fractional) 集")
        }
        return nil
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
        case .series: parts.append(FL("剧集", context: "series"))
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
        /// The inline 匹配海报… / 匹配… button follows the text.
        var offersMatch = false
        var offersKeepOn = false
        /// Custom label for the inline match button (defaults to `FL("匹配海报…")`).
        var matchButtonTitle: String? = nil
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
        case .none(.noticeUnanswered): return .hint(Hint(text: TitleDetailText.noticeUnanswered, offersKeepOn: true))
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

    /// Complete header card state following the active group (season, 特别篇, 关联剧集, 未匹配关联组, 未编号, or selected 剧场版 film)
    /// on a Home series page (Decision 11; UI spec §§0–3).
    struct GroupPresentation {
        var transitionKey: String
        var eyebrow: String
        var titlePrimary: String
        var titleSecondary: String?
        var fullTitle: String {
            if let secondary = titleSecondary, !secondary.isEmpty { return "\(titlePrimary) \(secondary)" }
            return titlePrimary
        }
        var metaLine: String
        var overviewArea: OverviewArea
        var fallbackChip: String?
        var posterTMDB: TMDBDetailImage?
        var usesFilmPlaceholderWhenNoPoster: Bool
        var usesOwnPosterOnly: Bool = false
        var relatedPosterKey: String? = nil
        var resume: Resume?
        var primary: Primary
        var primaryAccessibilityLabel: String
        var fromStartAccessibilityLabel: String
        var continueRequest: FlayerOpenRequest?
        var playFromStartRequest: FlayerOpenRequest?
        var targetFile: TitleDetailFile? = nil
        var accessibilityLabel: String
        var isUnmatchedFilm: Bool
        var isUnmatchedRelated: Bool = false
        var relatedUnitKey: String? = nil
        var openStandaloneTitle: String? = nil
        var openStandaloneAccessibilityLabel: String? = nil
    }

    /// Title shown in the scrolled sticky top bar: the active group presentation's title when a group card is shown,
    /// otherwise the local library display title (keeping pages without a picker identical to before).
    static func stickyTitle(presentation: GroupPresentation?, local: TitleDetailLocal) -> String {
        presentation?.fullTitle ?? local.displayTitle
    }

    /// True on a drive page when the active group contains the clicked file (`local.playbackFile`), so the header
    /// card (title, play, from start, mark) and sticky bar must keep targeting the clicked file exactly as on a
    /// drive page without units (S5). Always returns false on Home series pages.
    static func driveActiveGroupContainsPlaybackFile(
        local: TitleDetailLocal,
        selectedGroup: TitleDetailSeason.ID?,
        selectedFilm: TitleDetailMemberFilm?
    ) -> Bool {
        guard local.isDrive, let playbackID = local.playbackFile?.id else { return false }
        let resolvedGroupID = selectedGroup ?? TitleDetailEpisodes.initialSeason(local)
        if resolvedGroupID == .films {
            return selectedFilm?.files.contains(where: { $0.id == playbackID }) == true
        }
        guard let group = resolvedGroupID.flatMap({ id in local.seasons.first { $0.id == id } }) ?? local.seasons.first else {
            return false
        }
        return group.episodes.contains(where: { $0.id == playbackID })
    }

    /// Watched state for the detail header's mark button (both Home films and drive pages),
    /// routed through the single watched predicate (`watched && !isResumable`, 070-decision §6).
    static func isHeaderWatched(file: TitleDetailFile?) -> Bool {
        file?.isWatched == true
    }

    /// Resolves the action targets for a drive detail header's Play, From Start, and Mark buttons (S5):
    /// targets `local.playbackFile` whenever the active group contains the clicked file, and uses
    /// `presentation`'s group targets only when viewing another group (such as a related series or film unit).
    static func driveButtonTarget(
        local: TitleDetailLocal,
        presentation: GroupPresentation?,
        selectedGroup: TitleDetailSeason.ID?,
        selectedFilm: TitleDetailMemberFilm?
    ) -> (continueRequest: FlayerOpenRequest?, playFromStartRequest: FlayerOpenRequest?, targetFile: TitleDetailFile?, usesGroupTarget: Bool) {
        let usesGroupTarget = presentation != nil
            && !driveActiveGroupContainsPlaybackFile(local: local, selectedGroup: selectedGroup, selectedFilm: selectedFilm)
        return (
            continueRequest: (usesGroupTarget ? presentation?.continueRequest : nil) ?? local.continueRequest,
            playFromStartRequest: (usesGroupTarget ? presentation?.playFromStartRequest : nil) ?? local.playFromStartRequest,
            targetFile: (usesGroupTarget ? presentation?.targetFile : nil) ?? local.playbackFile,
            usesGroupTarget: usesGroupTarget
        )
    }

    /// Builds the group-aware header card presentation for a Home series page (`!local.isDrive && local.kind == .series`).
    /// Returns nil unless the group picker is shown (`TitleDetailEpisodes.options(local).count > 1`) or the active
    /// group is `.films`, so single-group series pages (including flat unnumbered folders and single-season shows)
    /// keep today's card, eyebrow, title, sticky bar, and no fallback chip.
    static func presentation(
        local: TitleDetailLocal,
        tmdb: TMDBTitleDetails?,
        enrichment: TitleDetailEnrichment<TMDBTitleDetails>?,
        seasonData: [Int: TMDBSeasonDetails],
        selectedGroup: TitleDetailSeason.ID?,
        selectedFilm: TitleDetailMemberFilm?,
        filmMatch: SeriesFilmMatcher.FilmMatchResult?,
        filmDetails: TMDBTitleDetails?,
        relatedDetails: [String: TMDBTitleDetails] = [:],
        relatedEnrichments: [String: TitleDetailEnrichment<TMDBTitleDetails>] = [:],
        relatedSeasonData: [String: [Int: TMDBSeasonDetails]] = [:],
        missing: Set<Int64>,
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> GroupPresentation? {
        guard local.kind == .series, (!local.isDrive || !local.relatedSeries.isEmpty || !local.films.isEmpty) else { return nil }
        let resolvedGroupID = selectedGroup ?? TitleDetailEpisodes.initialSeason(local)
        guard TitleDetailEpisodes.options(local, relatedDetails: relatedDetails).count > 1 || resolvedGroupID == .films else { return nil }

        let seriesName = nonEmpty(tmdb?.title) ?? local.displayTitle
        let seriesMeta = metaLine(local: local, tmdb: tmdb, drives: drives)
        let seriesOverviewArea = enrichment.map(overviewArea) ?? .none

        // 1. 剧场版: header card shows the selected film (including multi-part folder film units, UI spec §3).
        if resolvedGroupID == .films, let film = selectedFilm {
            let filmTitle = nonEmpty(filmDetails?.title)
                ?? nonEmpty(filmMatch?.candidate?.title)
                ?? nonEmpty(film.matchedTitle)
                ?? nonEmpty(film.unitFolderName)
                ?? film.descriptor.fallbackTitle(prefix: TitleDetailText.film)
            let metrics = TitleDetailFilms.multiPartMetrics(for: film, missing: missing)
            let year = TitleDetailFormat.year(of: filmDetails?.releaseDate ?? filmMatch?.candidate?.releaseDate) ?? film.matchedYear
            let runtimeText = filmDetails?.runtimeMinutes.flatMap(TitleDetailFormat.duration(minutes:))
                ?? TitleDetailFormat.duration(seconds: metrics.totalDuration > 0 ? metrics.totalDuration : film.file.duration)
            let eyebrow: String = {
                if let year, let runtimeText {
                    return FL("剧场版 · \(verbatim: String(year)) · \(verbatim: runtimeText)")
                }
                return [TitleDetailText.film, year.map(String.init), runtimeText].compactMap { $0 }.joined(separator: " · ")
            }()
            let filmMeta: String = {
                if let details = filmDetails {
                    var parts = details.genres.prefix(3).map(\.name).filter { !$0.isEmpty }
                    if let maker = (details.directors.first ?? details.creators.first)?.name, !maker.isEmpty {
                        parts.append(film.lockedTMDBTVSeriesID != nil ? FL("主创 \(verbatim: maker)") : FL("导演 \(verbatim: maker)"))
                    }
                    if !parts.isEmpty { return parts.joined(separator: " · ") }
                }
                return fileLocalFacts(
                    metrics.currentPart,
                    extraFacts: film.files.count > 1 ? [FL("\(film.files.count) 部分")] : [],
                    drives: drives
                )
            }()
            let isUnmatched = filmMatch == nil && film.lockedTMDBTVSeriesID == nil
            let area: OverviewArea = {
                if let text = nonEmpty(filmDetails?.overview) ?? nonEmpty(filmMatch?.candidate?.overview) {
                    return .overview(text)
                }
                if isUnmatched {
                    return .hint(Hint(text: FL("还没有这部电影的资料。"), offersMatch: true, matchButtonTitle: FL("匹配…")))
                }
                return .none
            }()
            let resume: Resume? = {
                if film.files.count > 1 {
                    guard metrics.hasProgress else { return nil }
                    let partNumber = metrics.currentPartIndex + 1
                    let caption: String = if let rem = metrics.remainingText {
                        FL("第 \(partNumber) 部分 · \(verbatim: rem)")
                    } else {
                        FL("第 \(partNumber) 部分")
                    }
                    return Resume(fraction: metrics.fraction ?? 0, caption: caption)
                }
                guard film.file.isResumable else { return nil }
                let caption = TitleDetailFormat.remaining(of: film.file) ?? ""
                guard !caption.isEmpty || film.file.duration > 0 else { return nil }
                let fraction = film.file.duration > 0 ? min(film.file.resumePosition / film.file.duration, 1) : 0
                return Resume(fraction: fraction, caption: caption)
            }()
            let isMissing = metrics.isDisabledMissing
            let resumable = film.files.count > 1 ? metrics.hasProgress : film.file.isResumable
            let primary = Primary(
                title: resumable ? TitleDetailText.resume : FL("播放"),
                symbol: "play.fill",
                isEnabled: !isMissing,
                showsFromStart: resumable,
                fileIsMissing: isMissing
            )
            let sep = FL("，")
            let a11yPrimary = primary.title + sep + filmTitle
            let a11yFromStart = TitleDetailText.playFromStart + sep + filmTitle
            let cardA11y = eyebrow.isEmpty ? filmTitle : filmTitle + sep + eyebrow
            return GroupPresentation(
                transitionKey: "films:\(film.id)",
                eyebrow: eyebrow,
                titlePrimary: filmTitle,
                titleSecondary: nil,
                metaLine: filmMeta,
                overviewArea: area,
                fallbackChip: nil,
                posterTMDB: filmDetails?.poster ?? filmMatch?.candidate?.poster,
                usesFilmPlaceholderWhenNoPoster: true,
                resume: resume,
                primary: primary,
                primaryAccessibilityLabel: a11yPrimary,
                fromStartAccessibilityLabel: a11yFromStart,
                continueRequest: film.files.count > 1 ? metrics.currentPart.continueRequest : film.file.continueRequest,
                playFromStartRequest: film.files.first?.playFromStartRequest ?? film.file.playFromStartRequest,
                targetFile: film.files.count > 1 ? metrics.currentPart : film.file,
                accessibilityLabel: cardA11y,
                isUnmatchedFilm: isUnmatched
            )
        }

        // 2. Episode groups: numbered season, 特别篇, related series, unmatched related group, or 未编号.
        let group = resolvedGroupID.flatMap { id in local.seasons.first { $0.id == id } } ?? local.seasons.first

        func scopedPlayback(in episodes: [TitleDetailFile], scopeLabel: String, showsSeasonInResume: Bool = true)
            -> (resume: Resume?, primary: Primary, a11yPrimary: String, a11yFromStart: String, continueReq: FlayerOpenRequest?, startReq: FlayerOpenRequest?, target: TitleDetailFile?) {
            let resumable: TitleDetailFile? = {
                if let pb = local.playbackFile, pb.isResumable, episodes.contains(where: { $0.id == pb.id }) {
                    return pb
                }
                return episodes.filter(\.isResumable).max { ($0.lastPlayed ?? .distantPast) < ($1.lastPlayed ?? .distantPast) }
            }()
            let target = resumable ?? episodes.first(where: { !$0.watched }) ?? episodes.first
            let firstEpisode = episodes.first
            let isResumable = resumable != nil
            let isMissing = target.map { missing.contains($0.id) } ?? false
            let primary = Primary(
                title: isResumable ? TitleDetailText.resume : FL("播放"),
                symbol: "play.fill",
                isEnabled: target != nil && !isMissing,
                showsFromStart: isResumable,
                fileIsMissing: isMissing
            )
            let resume: Resume? = {
                guard let file = resumable else { return nil }
                var parts: [String] = []
                if showsSeasonInResume {
                    if let season = file.season, season > 0 {
                        parts.append(TitleDetailText.season(season))
                    } else if file.isSpecialGroupMember {
                        parts.append(TitleDetailText.specials)
                    }
                }
                if let label = TitleDetailFormat.episodeLabel(file) { parts.append(label) }
                if let remaining = TitleDetailFormat.remaining(of: file) { parts.append(remaining) }
                guard !parts.isEmpty || file.duration > 0 else { return nil }
                let fraction = file.duration > 0 ? min(file.resumePosition / file.duration, 1) : 0
                return Resume(fraction: fraction, caption: parts.joined(separator: " · "))
            }()
            let sep = FL("，")
            let a11yPrimary = scopeLabel.isEmpty ? primary.title : primary.title + sep + scopeLabel
            let a11yFromStart = scopeLabel.isEmpty ? TitleDetailText.playFromStart : TitleDetailText.playFromStart + sep + scopeLabel
            return (resume, primary, a11yPrimary, a11yFromStart, target?.continueRequest, firstEpisode?.playFromStartRequest, target)
        }

        // 2a. Related series (`.related(key:)`, UI spec §1).
        if let group, case .related(let key) = group.id, let rel = local.relatedGroup(for: key) {
            let relTMDB = relatedDetails[key]
            let relEnrichment = relatedEnrichments[key]
            let relatedName = rel.displayTitle(parentTitle: seriesName, tmdbTitle: relTMDB?.title)
            let year = TitleDetailFormat.year(of: relTMDB?.releaseDate) ?? rel.matchedYear
            let tmdbEpTotal: Int = {
                let regularSeasons = (relTMDB?.seasons ?? []).filter { $0.seasonNumber > 0 }
                let sum = regularSeasons.compactMap(\.episodeCount).reduce(0, +)
                if sum > 0 { return sum }
                let loadedCount = (relatedSeasonData[key] ?? [:]).values.reduce(0) { $0 + $1.episodes.count }
                return loadedCount
            }()
            let totalCount = max(tmdbEpTotal, group.episodes.count)
            let eyebrow: String = {
                if let year, totalCount > 0 {
                    return FL("关联剧集 · \(verbatim: String(year)) · \(totalCount) 集")
                }
                return [FL("关联剧集"), year.map(String.init), totalCount > 0 ? TitleDetailFormat.count(totalCount) : nil]
                    .compactMap { $0 }.joined(separator: " · ")
            }()
            let relMeta: String = {
                if let relTMDB {
                    var parts = relTMDB.genres.prefix(3).map(\.name).filter { !$0.isEmpty }
                    if let creator = relTMDB.creators.first?.name, !creator.isEmpty {
                        parts.append(FL("主创 \(verbatim: creator)"))
                    }
                    let countries = relTMDB.productionCountries.compactMap { $0.name?.isEmpty == false ? $0.name : $0.code }.filter { !$0.isEmpty }
                    if let country = countries.first { parts.append(country) }
                    if !parts.isEmpty { return parts.joined(separator: " · ") }
                }
                return group.episodes.first.map { fileLocalFacts($0, drives: drives) } ?? ""
            }()
            let area: OverviewArea = {
                if let text = nonEmpty(relTMDB?.overview) {
                    return .overview(text)
                }
                guard let relEnrichment else { return .none }
                return overviewArea(relEnrichment)
            }()
            let distinctSeasons = Set(group.episodes.compactMap(\.season).filter { $0 > 0 })
            let multiSeason = distinctSeasons.count > 1
            let playback = scopedPlayback(in: group.episodes, scopeLabel: relatedName, showsSeasonInResume: multiSeason)
            return GroupPresentation(
                transitionKey: "related:\(key)",
                eyebrow: eyebrow,
                titlePrimary: relatedName,
                titleSecondary: nil,
                metaLine: relMeta,
                overviewArea: area,
                fallbackChip: nil,
                posterTMDB: relTMDB?.poster,
                usesFilmPlaceholderWhenNoPoster: false,
                usesOwnPosterOnly: true,
                relatedPosterKey: key,
                resume: playback.resume,
                primary: playback.primary,
                primaryAccessibilityLabel: playback.a11yPrimary,
                fromStartAccessibilityLabel: playback.a11yFromStart,
                continueRequest: playback.continueReq,
                playFromStartRequest: playback.startReq,
                targetFile: playback.target,
                accessibilityLabel: eyebrow.isEmpty ? relatedName : relatedName + FL("，") + eyebrow,
                isUnmatchedFilm: false,
                isUnmatchedRelated: false,
                relatedUnitKey: key,
                openStandaloneTitle: local.isDrive ? nil : FL("打开单独页面"),
                openStandaloneAccessibilityLabel: local.isDrive ? nil : FL("打开单独页面，\(verbatim: relatedName)")
            )
        }

        // 2b. Unmatched related group (`.relatedUnmatched(key:)`, UI spec §2).
        if let group, case .relatedUnmatched(let key) = group.id, let rel = local.relatedGroup(for: key) {
            let folderLabel = rel.folderName
            let totalCount = group.episodes.count
            let eyebrow = [FL("剧集", context: "series"), folderLabel, totalCount > 0 ? TitleDetailFormat.count(totalCount) : nil]
                .compactMap { $0 }.joined(separator: " · ")
            let area = OverviewArea.hint(Hint(
                text: FL("还没有“\(verbatim: folderLabel)”的在线资料。"),
                offersMatch: !local.isDrive,
                matchButtonTitle: FL("匹配…")
            ))
            let distinctSeasons = Set(group.episodes.compactMap(\.season).filter { $0 > 0 })
            let playback = scopedPlayback(in: group.episodes, scopeLabel: folderLabel, showsSeasonInResume: distinctSeasons.count > 1)
            let fullTitle = "\(seriesName) \(folderLabel)"
            return GroupPresentation(
                transitionKey: "relatedUnmatched:\(key)",
                eyebrow: eyebrow,
                titlePrimary: seriesName,
                titleSecondary: folderLabel,
                metaLine: seriesMeta,
                overviewArea: area,
                fallbackChip: FL("这一组没有单独的海报，显示的是剧集的"),
                posterTMDB: nil,
                usesFilmPlaceholderWhenNoPoster: false,
                resume: playback.resume,
                primary: playback.primary,
                primaryAccessibilityLabel: playback.a11yPrimary,
                fromStartAccessibilityLabel: playback.a11yFromStart,
                continueRequest: playback.continueReq,
                playFromStartRequest: playback.startReq,
                targetFile: playback.target,
                accessibilityLabel: fullTitle + FL("，") + eyebrow,
                isUnmatchedFilm: false,
                isUnmatchedRelated: true,
                relatedUnitKey: key
            )
        }

        if let group, case .numbered(let number) = group.id {
            let summary = tmdb?.seasons.first { $0.seasonNumber == number }
            let detail = seasonData[number]
            let seasonLabel = TitleDetailText.season(number)
            let rawSeasonName = nonEmpty(detail?.name) ?? nonEmpty(summary?.name)
            let seasonTitle = (rawSeasonName != nil && rawSeasonName != seriesName) ? rawSeasonName! : seasonLabel
            let year = TitleDetailFormat.year(of: detail?.airDate ?? summary?.airDate)
            let totalCount = max(summary?.episodeCount ?? 0, group.episodes.count)
            let eyebrow: String = {
                if let year, totalCount > 0 {
                    return FL("剧集 · \(verbatim: seasonLabel) · \(verbatim: String(year)) · \(totalCount) 集")
                }
                var parts = [FL("剧集", context: "series"), seasonLabel]
                if let year { parts.append(String(year)) }
                if totalCount > 0 { parts.append(TitleDetailFormat.count(totalCount)) }
                return parts.joined(separator: " · ")
            }()
            let seasonOverview = nonEmpty(detail?.overview) ?? nonEmpty(summary?.overview)
            let area: OverviewArea = seasonOverview.map(OverviewArea.overview) ?? seriesOverviewArea
            let playback = scopedPlayback(in: group.episodes, scopeLabel: seasonLabel)
            let fullTitle = "\(seriesName) \(seasonTitle)"
            return GroupPresentation(
                transitionKey: "season:\(number)",
                eyebrow: eyebrow,
                titlePrimary: seriesName,
                titleSecondary: seasonTitle,
                metaLine: seriesMeta,
                overviewArea: area,
                fallbackChip: nil,
                posterTMDB: detail?.poster ?? summary?.poster,
                usesFilmPlaceholderWhenNoPoster: false,
                resume: playback.resume,
                primary: playback.primary,
                primaryAccessibilityLabel: playback.a11yPrimary,
                fromStartAccessibilityLabel: playback.a11yFromStart,
                continueRequest: playback.continueReq,
                playFromStartRequest: playback.startReq,
                targetFile: playback.target,
                accessibilityLabel: fullTitle + FL("，") + eyebrow,
                isUnmatchedFilm: false
            )
        }

        if let group, group.id == .specials || group.id == .unnumbered {
            let isSpecials = group.id == .specials
            let groupLabel = TitleDetailEpisodes.title(for: group.id)
            let summary0 = isSpecials ? tmdb?.seasons.first { $0.seasonNumber == 0 } : nil
            let detail0 = isSpecials ? seasonData[0] : nil
            let poster0 = detail0?.poster ?? summary0?.poster
            let overview0 = nonEmpty(detail0?.overview) ?? nonEmpty(summary0?.overview)
            let hasOwnArtOrOverview = isSpecials && (poster0 != nil || overview0 != nil)
            let totalCount = max(summary0?.episodeCount ?? 0, group.episodes.count)
            let eyebrow = [FL("剧集", context: "series"), groupLabel, totalCount > 0 ? TitleDetailFormat.count(totalCount) : nil]
                .compactMap { $0 }.joined(separator: " · ")
            let fallbackChip: String? = {
                if isSpecials {
                    return hasOwnArtOrOverview ? nil : FL("特别篇没有单独的海报和简介，显示的是剧集的")
                }
                return FL("未编号的文件没有单独的海报和简介，显示的是剧集的")
            }()
            let area: OverviewArea = overview0.map(OverviewArea.overview) ?? seriesOverviewArea
            let playback = scopedPlayback(in: group.episodes, scopeLabel: groupLabel)
            let fullTitle = "\(seriesName) \(groupLabel)"
            return GroupPresentation(
                transitionKey: isSpecials ? "specials" : "unnumbered",
                eyebrow: eyebrow,
                titlePrimary: seriesName,
                titleSecondary: groupLabel,
                metaLine: seriesMeta,
                overviewArea: area,
                fallbackChip: fallbackChip,
                posterTMDB: hasOwnArtOrOverview ? poster0 : nil,
                usesFilmPlaceholderWhenNoPoster: false,
                resume: playback.resume,
                primary: playback.primary,
                primaryAccessibilityLabel: playback.a11yPrimary,
                fromStartAccessibilityLabel: playback.a11yFromStart,
                continueRequest: playback.continueReq,
                playFromStartRequest: playback.startReq,
                targetFile: playback.target,
                accessibilityLabel: fullTitle + FL("，") + eyebrow,
                isUnmatchedFilm: false
            )
        }

        // Fallback (no groups / empty series): default series card.
        let eyebrow = Self.eyebrow(local: local, tmdb: tmdb)
        let primary = Self.primary(local: local, missing: missing)
        return GroupPresentation(
            transitionKey: "series",
            eyebrow: eyebrow,
            titlePrimary: seriesName,
            titleSecondary: nil,
            metaLine: seriesMeta,
            overviewArea: seriesOverviewArea,
            fallbackChip: nil,
            posterTMDB: nil,
            usesFilmPlaceholderWhenNoPoster: false,
            resume: Self.resume(local: local),
            primary: primary,
            primaryAccessibilityLabel: primary.title,
            fromStartAccessibilityLabel: TitleDetailText.playFromStart,
            continueRequest: local.continueRequest,
            playFromStartRequest: local.playFromStartRequest,
            accessibilityLabel: eyebrow.isEmpty ? seriesName : seriesName + FL("，") + eyebrow,
            isUnmatchedFilm: false
        )
    }

    static func fileLocalFacts(_ file: TitleDetailFile, extraFacts: [String] = [], drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> String {
        var parts: [String] = []
        if let text = TitleDetailFormat.resolution(file.technical) { parts.append(text) }
        if let codec = file.technical.videoCodec, !codec.isEmpty { parts.append(codec) }
        if let codec = file.technical.audioCodec, !codec.isEmpty { parts.append(codec) }
        for extra in extraFacts where !extra.isEmpty { parts.append(extra) }
        if let folder = TitleDetailFormat.folder(of: file.url) {
            parts.append(FL("位于 \(verbatim: folder)"))
        } else if let driveName = drives.displayName(of: file.url), !driveName.isEmpty {
            parts.append(driveName)
        }
        return parts.joined(separator: " · ")
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Placement note formatting

enum TitleDetailPlacementFormat {
    static func symbol(for note: TitleDetailPlacementNote) -> String {
        switch note {
        case .byLengthFilm, .byLengthSpecial: return "ruler"
        case .manual: return "pencil"
        }
    }

    static func label(for note: TitleDetailPlacementNote) -> String {
        switch note {
        case .byLengthFilm, .byLengthSpecial: return FL("按时长归类")
        case .manual: return FL("手动归类")
        }
    }

    static func tooltip(for note: TitleDetailPlacementNote) -> String {
        switch note {
        case .byLengthFilm(let folderLabel, let fileMinutes, let episodeMinutes):
            return FL("这个文件在“\(verbatim: folderLabel)”文件夹里，但长 \(fileMinutes) 分钟，远超本季每集的 \(episodeMinutes) 分钟，所以归为剧场版。")
        case .byLengthSpecial(let folderLabel, let fileMinutes, let episodeMinutes, _):
            if episodeMinutes > 0 {
                return FL("这个文件在“\(verbatim: folderLabel)”文件夹里，长 \(fileMinutes) 分钟，与本季每集的 \(episodeMinutes) 分钟不同且符合特别篇时长，所以归为特别篇。")
            }
            return FL("这个文件在“\(verbatim: folderLabel)”文件夹里，长 \(fileMinutes) 分钟，符合特别篇时长，所以归为特别篇。")
        case .manual:
            return FL("你手动把它归到了这里。可以在菜单里“恢复自动判断”。")
        }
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
        var character: String?

        /// Visual captions can omit the role prefix in a compact card. Speech keeps the relationship explicit.
        var accessibilityRoleText: String {
            character.map { FL("饰 \(verbatim: $0)", context: "accessibility") } ?? ""
        }
    }

    static let maximum = 12

    /// At most twelve people, in TMDB's order; none without a name. `饰 %@` is the role line.
    static func items(_ tmdb: TMDBTitleDetails?) -> [Item] {
        guard let tmdb else { return [] }
        return tmdb.cast.filter { !$0.name.isEmpty }.prefix(maximum).enumerated().map { index, member in
            let role = member.character?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Item(id: index, name: member.name, role: role.isEmpty ? nil : FL("饰 \(verbatim: role)"), profile: member.profile,
                        initial: member.name.first.map { String($0) } ?? "", character: role.isEmpty ? nil : role)
        }
    }

    static func countText(_ count: Int) -> String { FL("\(count) 人") }
}

enum TitleDetailInfo {
    /// The rows of 详细信息, each only when TMDB gave it: 原名 (only when it differs from the title shown), 上映日期 / 首播日期, 片长 (film),
    /// 类型, 导演 / 主创, 制片国家或地区.
    static func rows(local: TitleDetailLocal, tmdb: TMDBTitleDetails?, locale: Locale = FlayerL10n.locale) -> [(label: String, value: String)] {
        rows(kind: local.kind, displayTitle: local.displayTitle, tmdb: tmdb, locale: locale)
    }

    static func rows(kind: TitleDetailKind, displayTitle: String, tmdb: TMDBTitleDetails?, locale: Locale = FlayerL10n.locale) -> [(label: String, value: String)] {
        guard let tmdb else { return [] }
        var rows: [(String, String)] = []
        let shown = (tmdb.title ?? displayTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        if let original = tmdb.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !original.isEmpty, original != shown {
            rows.append((FL("原名"), original))
        }
        if let date = TitleDetailFormat.date(tmdb.releaseDate, locale: locale) {
            rows.append((kind == .series ? FL("首播日期") : FL("上映日期"), date))
        }
        if kind != .series, let runtime = tmdb.runtimeMinutes, let text = TitleDetailFormat.duration(minutes: runtime) {
            rows.append((FL("片长"), text))
        }
        let genres = tmdb.genres.map(\.name).filter { !$0.isEmpty }
        if !genres.isEmpty { rows.append((FL("类型"), genres.joined(separator: " · "))) }
        let makers = (kind == .series ? tmdb.creators : tmdb.directors).map(\.name).filter { !$0.isEmpty }
        if !makers.isEmpty { rows.append((kind == .series ? FL("主创") : FL("导演"), makers.joined(separator: " · "))) }
        let countries = tmdb.productionCountries.compactMap { $0.name?.isEmpty == false ? $0.name : $0.code }.filter { !$0.isEmpty }
        if !countries.isEmpty { rows.append((FL("制片国家或地区"), countries.joined(separator: " · "))) }
        return rows
    }
}

// MARK: - Files

enum TitleDetailFiles {
    enum PictureSource: Equatable, Sendable {
        case backdrop(TMDBDetailImage)
        case drivePicture(fileID: Int64, order: Int)
        case localFrame(URL)
        case poster
        case none
    }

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
        var still: TMDBDetailImage? = nil
        var localFrame: URL? = nil
        var progress: Double? = nil
        var status: TitleDetailEpisodes.Status = .none
        var isResumable = false
        var caption: String? = nil
        var order = 0
    }

    /// Decides which picture source a film file row should display (070-decision §6, UI spec §1):
    /// matched 16:9 backdrop -> extracted frame (local thumbnail cache or drive picture) -> poster -> none.
    static func pictureSource(
        for row: Row,
        hasBackdropImage: Bool,
        hasDrivePicture: Bool,
        hasLocalFrameImage: Bool,
        hasPosterImage: Bool
    ) -> PictureSource {
        if let still = row.still, hasBackdropImage { return .backdrop(still) }
        if row.isDrive {
            if hasDrivePicture { return .drivePicture(fileID: row.id, order: row.order) }
        } else if let frame = row.localFrame, hasLocalFrameImage {
            return .localFrame(frame)
        }
        if hasPosterImage { return .poster }
        return .none
    }

    static func rows(local: TitleDetailLocal, tmdb: TMDBTitleDetails? = nil, missing: Set<Int64>,
                     drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                     driveName: String? = nil) -> [Row] {
        let singleFileMatchedName: String? = {
            guard !local.isDrive, local.kind != .series, local.files.count == 1,
                  let locked = local.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !locked.isEmpty else {
                return nil
            }
            if let tmdbTitle = tmdb?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !tmdbTitle.isEmpty {
                return tmdbTitle
            }
            return locked
        }()
        let playbackID = local.playbackFile?.id
        let orderedFiles: [TitleDetailFile] = {
            guard local.files.count > 1 else { return local.files }
            return local.files.enumerated().sorted { lhs, rhs in
                let lhsPlayback = playbackID != nil && lhs.element.id == playbackID
                let rhsPlayback = playbackID != nil && rhs.element.id == playbackID
                if lhsPlayback != rhsPlayback { return lhsPlayback }
                switch (lhs.element.lastPlayed, rhs.element.lastPlayed) {
                case let (a?, b?) where a != b:
                    return a > b
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    break
                }
                let lhsPath = lhs.element.url.isFileURL ? lhs.element.url.standardizedFileURL.path : lhs.element.url.absoluteString
                let rhsPath = rhs.element.url.isFileURL ? rhs.element.url.standardizedFileURL.path : rhs.element.url.absoluteString
                if lhsPath != rhsPath { return lhsPath < rhsPath }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }()
        let resolvedDriveCaption = driveName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return orderedFiles.enumerated().map { index, file in
            let isMissing = missing.contains(file.id)
            let hasLibraryState = !file.allMediaIDs.isEmpty || file.watched || file.isResumable || file.lastPlayed != nil
            let name = singleFileMatchedName ?? (local.isDrive ? file.title : TitleDetailFormat.displayFileName(of: file))
            let folder = local.isDrive ? nil : TitleDetailFormat.secondaryLocation(of: file.url, drives: drives)
            let caption: String? = local.isDrive
                ? ((resolvedDriveCaption?.isEmpty == false) ? resolvedDriveCaption : drives.displayName(of: file.url))
                : folder
            let remaining = TitleDetailFormat.remaining(of: file)
            let status: TitleDetailEpisodes.Status = file.isWatched
                ? .watched
                : (remaining.map(TitleDetailEpisodes.Status.remaining) ?? .none)
            let progress: Double? = (file.isResumable && file.duration > 0) ? min(file.resumePosition / file.duration, 1) : nil
            let localFrame: URL? = {
                guard !local.isDrive else { return nil }
                if let thumb = file.frameThumbnailFile { return thumb }
                if file.url.isFileURL && !isMissing { return file.url }
                return nil
            }()
            return Row(id: file.id, name: name,
                       folder: folder,
                       badges: TitleDetailFormat.badges(file, skipsUnknown: true), isMissing: isMissing,
                       canReveal: !local.isDrive && file.url.isFileURL && !isMissing,
                       isPinned: local.pinnedFileID == file.id, isDrive: local.isDrive, isWatched: file.isWatched,
                       canRemoveFromRecent: !local.isDrive && hasLibraryState,
                       still: tmdb?.backdrop,
                       localFrame: localFrame,
                       progress: progress,
                       status: status,
                       isResumable: file.isResumable,
                       caption: caption,
                       order: index)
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

    /// Series-row placement & matching menu section (Home series rows only, Decision 13; UI spec).
    struct PlacementSection: Equatable {
        var currentRole: MediaPlacementRole
        var offersMatch: Bool
        var offersRemoveFromSeries: Bool
        var offersRestoreAutomatic: Bool

        static func forEpisodeRow(groupID: TitleDetailSeason.ID, hasManualPlacement: Bool, isDrive: Bool) -> PlacementSection? {
            guard !isDrive, !groupID.isRelatedGroup else { return nil }
            let role: MediaPlacementRole = groupID == .specials ? .special : .episode
            return PlacementSection(
                currentRole: role,
                offersMatch: groupID == .specials,
                offersRemoveFromSeries: false,
                offersRestoreAutomatic: hasManualPlacement
            )
        }

        static func forFilmRow(hasManualPlacement: Bool) -> PlacementSection {
            PlacementSection(
                currentRole: .film,
                offersMatch: true,
                offersRemoveFromSeries: true,
                offersRestoreAutomatic: hasManualPlacement
            )
        }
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
        var count: Int = 0
        var startsSection: Bool = false

        var accessibilityLabel: String {
            guard count > 0 else { return title }
            let countText = id == .films ? FL("\(count) 部") : TitleDetailFormat.count(count)
            return title + FL("，") + countText
        }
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

        /// Visual label only. The row's spoken status remains present when the still shows a check.
        func visualLabel(checkOnStill: Bool) -> String? {
            switch self {
            case .watched: return checkOnStill ? nil : FL("已看完")
            case .remaining(let text): return text
            case .none: return nil
            }
        }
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
        /// A drive page: the file the page was opened on is identified by its fill and dot when other files are present; the menu has the drive's entries.
        var isPinned = false
        var isDrive = false
        var isWatched = false
        /// Position in the episode group (used as ascending request order on drive detail pages).
        var order = 0
        /// Alternate copies of the same episode on other drives or volumes (Home pages only).
        var alternates: [TitleDetailRowMenu.Alternate] = []
        /// Whether this Home row has a library record that can be removed from recent.
        var canRemoveFromRecent = false
        /// Optional placement note shown after the caption (`按时长归类` or `手动归类`).
        var placementNote: TitleDetailPlacementNote? = nil
        /// Whether this file has an explicit `media_placement` override (controls `恢复自动判断` in the row menu).
        var hasManualPlacement = false
        /// Matched TMDB Season 0 episode number when in `.specials` (used as checkmark in `匹配…` dialog).
        var matchedSpecialNumber: Int? = nil
    }

    /// A slim inline pointer row shown inside a numbered season's episode list for a decimal special
    /// (`8.5`, `17.5`, etc.) belonging to that season on Home (`!local.isDrive`).
    /// Never counted in season totals or next-up.
    struct PointerRow: Identifiable, Equatable {
        var id: Int64
        var label: String
        var fractionalLabel: String
        var afterEpisode: Int
        var status: Status
        var isMissing: Bool
        var isResumable: Bool
        var isWatched: Bool
        var canReveal: Bool
        var alternates: [TitleDetailRowMenu.Alternate] = []
        var canRemoveFromRecent = false
        var hasManualPlacement = false
        var matchedSpecialNumber: Int? = nil
        var accessibilityLabel: String
        var playAccessibilityLabel: String
    }

    enum ListItem: Identifiable, Equatable {
        case episode(Row)
        case specialPointer(PointerRow)

        var id: Int64 {
            switch self {
            case .episode(let row): return row.id
            case .specialPointer(let pointer): return pointer.id
            }
        }

        var isMissing: Bool {
            switch self {
            case .episode(let row): return row.isMissing
            case .specialPointer(let pointer): return pointer.isMissing
            }
        }

        var isPinned: Bool {
            if case .episode(let row) = self { return row.isPinned }
            return false
        }

        var isNextUp: Bool {
            if case .episode(let row) = self { return row.isNextUp }
            return false
        }
    }

    static func seasonID(of file: TitleDetailFile) -> TitleDetailSeason.ID {
        if file.isSpecialGroupMember { return .specials }
        if let season = file.season, season > 0 { return .numbered(season) }
        return .unnumbered
    }

    static func title(
        for id: TitleDetailSeason.ID,
        local: TitleDetailLocal? = nil,
        relatedDetails: [String: TMDBTitleDetails] = [:]
    ) -> String {
        switch id {
        case .films: return TitleDetailText.films
        case .specials: return TitleDetailText.specials
        case .numbered(let number): return TitleDetailText.season(number)
        case .related(let key):
            if let rel = local?.relatedGroup(for: key) {
                return rel.displayTitle(parentTitle: local?.displayTitle ?? "", tmdbTitle: relatedDetails[key]?.title)
            }
            if let t = relatedDetails[key]?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return t
            }
            return key
        case .relatedUnmatched(let key):
            if let rel = local?.relatedGroup(for: key) {
                return rel.folderName
            }
            return key
        case .unnumbered: return TitleDetailText.unnumbered
        }
    }

    /// The picker's segments in UI spec §0 order: `剧场版`, `特别篇`, `第 1 季 … 第 n 季`, related series,
    /// unmatched related groups, `未编号`. Inserts `startsSection = true` before the first related/unmatched-related
    /// item and before `未编号` (for pop-up menu dividers only). Empty when there is one group or none.
    static func options(_ local: TitleDetailLocal, relatedDetails: [String: TMDBTitleDetails] = [:]) -> [SeasonOption] {
        var result: [SeasonOption] = []
        if !local.films.isEmpty {
            result.append(SeasonOption(id: .films, title: title(for: .films), count: local.films.count))
        }
        var addedRelatedDivider = false
        for season in local.seasons {
            let starts: Bool
            if season.id.isRelatedGroup {
                starts = !addedRelatedDivider && !result.isEmpty
                addedRelatedDivider = true
            } else if season.id == .unnumbered {
                starts = !result.isEmpty
            } else {
                starts = false
            }
            result.append(SeasonOption(
                id: season.id,
                title: title(for: season.id, local: local, relatedDetails: relatedDetails),
                count: season.episodes.count,
                startsSection: starts
            ))
        }
        return result.count > 1 ? result : []
    }

    /// The group initially selected when opening the page: `.films` when resuming a member film (Decision 9),
    /// else the season of the playback file, else of the next-up file, else the first numbered season,
    /// else the first non-related episode group, else the first episode group, else `.films` when only films exist.
    /// Never picks a related group unless the playback/next-up file lies in it (UI spec §0).
    static func initialSeason(_ local: TitleDetailLocal) -> TitleDetailSeason.ID? {
        if local.initialFilmKey != nil, !local.films.isEmpty { return .films }
        let ids = Set(local.seasons.map(\.id))
        if let file = local.playbackFile, ids.contains(seasonID(of: file)) { return seasonID(of: file) }
        if let file = local.nextUp, ids.contains(seasonID(of: file)) { return seasonID(of: file) }
        if let numbered = local.seasons.first(where: { if case .numbered = $0.id { return true } else { return false } }) { return numbered.id }
        if let own = local.seasons.first(where: { !$0.id.isRelatedGroup }) { return own.id }
        if let first = local.seasons.first?.id { return first }
        if !local.films.isEmpty { return .films }
        return nil
    }

    /// Default selected film in `剧场版`: the film being resumed from Home if any, else the most recently played
    /// film, else the first film in sorted release order (Decision 11).
    static func defaultFilmKey(in films: [TitleDetailMemberFilm], initialFilmKey: String? = nil) -> String? {
        if let initialFilmKey, films.contains(where: { $0.id == initialFilmKey }) {
            return initialFilmKey
        }
        let mostRecent = films
            .compactMap { film -> (id: String, date: Date)? in
                guard let played = film.lastPlayed else { return nil }
                return (film.id, played)
            }
            .max { $0.date < $1.date }
        return mostRecent?.id ?? films.first?.id
    }

    /// The summary line under the header: `第 1 季 · 10 集 · 已看 3 集 · 2019` or `时轨之门 0 · 24 集 · 已看 3 集 · 2018`.
    static func summary(
        group: TitleDetailSeason,
        local: TitleDetailLocal,
        tmdbSeason: TMDBTitleDetails.SeasonCount?,
        showsSeasonName: Bool,
        relatedDetails: [String: TMDBTitleDetails] = [:]
    ) -> String {
        var parts: [String] = []
        if showsSeasonName { parts.append(title(for: group.id, local: local, relatedDetails: relatedDetails)) }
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
    /// `unnumberedSeasons`, when the caller passes TMDB's season list. Home `.specials` rows join TMDB Season 0 through
    /// `TitleDetailSpecialMatcher`.
    static func rows(group: TitleDetailSeason, local: TitleDetailLocal, season: TMDBSeasonDetails?, tmdbReady: Bool, missing: Set<Int64>,
                     unnumberedSeasons: [Int: TMDBSeasonDetails] = [:], tmdbSeasons: [TMDBSeasonSummary] = [],
                     tmdbTitles: [String] = [],
                     specialMatches precomputedSpecialMatches: [Int64: TMDBEpisodeDetails]? = nil,
                     relatedSeasonsByNumber: [Int: TMDBSeasonDetails] = [:],
                     locale: Locale = FlayerL10n.locale, driveFacts: (Int64) -> String? = { _ in nil },
                     drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                     volumeName: (URL) -> String? = TitleDetailFormat.defaultVolumeName) -> [Row] {
        let numberedGroup = group.seasonNumber != nil
        let isRelatedMatched: Bool = if case .related = group.id { true } else { false }
        let distinctRelatedSeasons = group.id.isRelatedGroup ? Set(group.episodes.compactMap(\.season).filter { $0 > 0 }) : []
        let multiSeasonRelated = distinctRelatedSeasons.count > 1
        let unnumberedJoin = group.id == .unnumbered && !tmdbSeasons.isEmpty
        let isHomeSpecials = !local.isDrive && group.id == .specials
        let specialMatches: [Int64: TMDBEpisodeDetails]
        if isHomeSpecials, let season {
            if let precomputedSpecialMatches {
                specialMatches = precomputedSpecialMatches
            } else {
                let expectedCount = tmdbSeasons.first(where: { $0.seasonNumber == 0 })?.episodeCount
                let seriesTitles = ([local.displayTitle] + tmdbTitles).filter { !$0.isEmpty }
                specialMatches = TitleDetailSpecialMatcher.match(
                    files: group.episodes,
                    episodes: season.episodes,
                    expectedSeasonCount: expectedCount,
                    seriesTitles: seriesTitles
                )
            }
        } else {
            specialMatches = [:]
        }
        /// The TMDB season data an episode number of this group is looked up in, and its number there.
        func place(_ number: Int, fileSeason: Int?) -> (data: TMDBSeasonDetails?, episode: Int)? {
            if numberedGroup { return (season, number) }
            if isRelatedMatched {
                let targetSeason = fileSeason ?? 1
                let data = relatedSeasonsByNumber[targetSeason] ?? season
                return (data, number)
            }
            guard unnumberedJoin, let position = tmdbPosition(ofUnnumbered: number, seasons: tmdbSeasons) else { return nil }
            return (unnumberedSeasons[position.season], position.episode)
        }
        func lookup(_ number: Int, fileSeason: Int?) -> TMDBEpisodeDetails? {
            guard let place = place(number, fileSeason: fileSeason) else { return nil }
            return place.data?.episodes.first { $0.number == place.episode }
        }
        return group.episodes.enumerated().map { index, file in
            let remote: TMDBEpisodeDetails? = isHomeSpecials ? specialMatches[file.id] : file.episode.flatMap { lookup($0, fileSeason: file.season) }
            let hasSeasonData: Bool = isHomeSpecials
                ? (season != nil && (file.episode != nil || remote != nil))
                : (file.episode.flatMap { place($0, fileSeason: file.season) }?.data != nil)
            let isMissing = missing.contains(file.id)
            let label: String? = {
                if multiSeasonRelated, let s = file.season, s > 0, let ep = file.episode {
                    return FL("第 \(s) 季 · 第 \(ep) 集")
                }
                return TitleDetailFormat.episodeLabel(file)
            }()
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
            var remoteStrippedToEmpty = false
            if let remote {
                if let rawName = remote.name?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
                    let displayRemote: String
                    if isHomeSpecials, file.episode == nil, let fractional = file.fractionalEpisode {
                        displayRemote = TitleDetailSpecialMatcher.stripLeadingFractional(fractional, from: rawName)
                        if displayRemote.isEmpty { remoteStrippedToEmpty = true }
                    } else {
                        displayRemote = rawName
                    }
                    if !displayRemote.isEmpty {
                        remoteNames = [displayRemote]
                    }
                }
                if range, let last = file.episodeEnd, let end = lookup(last, fileSeason: file.season),
                   let name = end.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, !remoteNames.contains(name) {
                    remoteNames.append(name)
                }
            }
            let rowTitle: String
            if let label {
                let localName = file.episodeTitle.map(FlayerDisplayText.sanitized)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if !remoteNames.isEmpty {
                    rowTitle = label + " · " + remoteNames.joined(separator: " / ")
                } else if remoteStrippedToEmpty {
                    rowTitle = label
                } else if let localName, !localName.isEmpty {
                    rowTitle = label + " · " + localName
                } else {
                    rowTitle = label
                }
            } else if isHomeSpecials {
                let localName = file.episodeTitle.map(FlayerDisplayText.sanitized)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if !remoteNames.isEmpty {
                    rowTitle = remoteNames.joined(separator: " / ")
                } else if let localName, !localName.isEmpty {
                    rowTitle = localName
                } else if let tag = file.specialTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
                    rowTitle = tag
                } else {
                    rowTitle = TitleDetailText.specials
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
                let shownName: String? = (isHomeSpecials && baseName == rowTitle) ? nil : baseName
                caption = [shownName, driveName, alsoOnText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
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
            let status: Status = file.isWatched ? .watched : (remaining.map(Status.remaining) ?? .none)
            // On multi-file drive pages the clicked file has a fill and dot instead of 接着看.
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
            let baseA11y = nextUp ? TitleDetailText.nextUp + ", " + spoken : spoken
            let a11yLabel: String = {
                if let note = file.placementNote {
                    return baseA11y + FL("，") + TitleDetailPlacementFormat.label(for: note)
                }
                return baseA11y
            }()
            let hasLibraryState = !file.allMediaIDs.isEmpty || file.watched || file.isResumable || file.lastPlayed != nil
            return Row(id: file.id, title: rowTitle, caption: caption, badges: badges, overview: overview, still: remote?.still,
                       localFrame: file.frameThumbnailFile, progress: file.isResumable && file.duration > 0 ? min(file.resumePosition / file.duration, 1) : nil,
                       status: status, isNextUp: nextUp, isMissing: isMissing, isResumable: file.isResumable,
                       canReveal: !local.isDrive && file.url.isFileURL && !isMissing,
                       folder: local.isDrive ? nil : TitleDetailFormat.secondaryLocation(of: file.url, drives: drives),
                       accessibilityLabel: a11yLabel, accessibilityValue: value.joined(separator: ", "),
                       isPinned: local.pinnedFileID == file.id, isDrive: local.isDrive, isWatched: status == .watched, order: index,
                       alternates: alternates, canRemoveFromRecent: !local.isDrive && hasLibraryState,
                       placementNote: file.placementNote, hasManualPlacement: file.manualPlacement != nil,
                       matchedSpecialNumber: isHomeSpecials ? remote?.number : nil)
        }
    }

    /// The label of a row's play button: `播放 第 5 集`.
    static func playLabel(for row: Row) -> String { FL("播放 \(verbatim: row.title.components(separatedBy: " · ").first ?? row.title)") }

    /// Builds the displayed items for `group`: regular episode rows interleaved with slim inline pointer rows
    /// for decimal specials belonging to a numbered season on Home (`!local.isDrive`).
    /// Does not alter `group.episodes`, `summary`, or `nextUp`.
    static func listItems(
        group: TitleDetailSeason,
        local: TitleDetailLocal,
        season: TMDBSeasonDetails?,
        tmdbReady: Bool,
        missing: Set<Int64>,
        unnumberedSeasons: [Int: TMDBSeasonDetails] = [:],
        tmdbSeasons: [TMDBSeasonSummary] = [],
        tmdbTitles: [String] = [],
        specialMatches precomputedSpecialMatches: [Int64: TMDBEpisodeDetails]? = nil,
        season0Details: TMDBSeasonDetails? = nil,
        relatedSeasonsByNumber: [Int: TMDBSeasonDetails] = [:],
        locale: Locale = FlayerL10n.locale,
        driveFacts: (Int64) -> String? = { _ in nil },
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
        volumeName: (URL) -> String? = TitleDetailFormat.defaultVolumeName
    ) -> [ListItem] {
        let episodeRows = rows(
            group: group,
            local: local,
            season: season,
            tmdbReady: tmdbReady,
            missing: missing,
            unnumberedSeasons: unnumberedSeasons,
            tmdbSeasons: tmdbSeasons,
            tmdbTitles: tmdbTitles,
            specialMatches: group.id == .specials ? precomputedSpecialMatches : nil,
            relatedSeasonsByNumber: relatedSeasonsByNumber,
            locale: locale,
            driveFacts: driveFacts,
            drives: drives,
            volumeName: volumeName
        )
        guard !local.isDrive,
              case .numbered(let seasonNumber) = group.id,
              let specialsGroup = local.seasons.first(where: { $0.id == .specials }),
              !specialsGroup.episodes.isEmpty else {
            return episodeRows.map(ListItem.episode)
        }

        let numberedSeasonCount = local.seasons.reduce(0) { count, s in
            if case .numbered = s.id { return count + 1 }
            return count
        }

        struct CandidatePointer {
            var file: TitleDetailFile
            var whole: Int
            var value: Double
            var normalized: String
        }

        let eligible: [CandidatePointer] = specialsGroup.episodes.compactMap { file in
            guard let order = TitleDetailFile.decimalSpecialOrder(file.fractionalEpisode) else { return nil }
            if numberedSeasonCount > 1 {
                let origin = MediaTitleParser.specialOriginSeason(of: file.url)
                    ?? file.alternateSources.lazy.compactMap({ MediaTitleParser.specialOriginSeason(of: $0.url) }).first
                guard origin == seasonNumber else { return nil }
            }
            return CandidatePointer(file: file, whole: order.whole, value: order.value, normalized: order.normalized)
        }.sorted { lhs, rhs in
            if lhs.whole != rhs.whole { return lhs.whole < rhs.whole }
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.file.id < rhs.file.id
        }

        guard !eligible.isEmpty else {
            return episodeRows.map(ListItem.episode)
        }

        let resolvedSpecialMatches: [Int64: TMDBEpisodeDetails]
        if let precomputedSpecialMatches {
            resolvedSpecialMatches = precomputedSpecialMatches
        } else if let season0Details {
            let expectedCount = tmdbSeasons.first(where: { $0.seasonNumber == 0 })?.episodeCount
            let seriesTitles = ([local.displayTitle] + tmdbTitles).filter { !$0.isEmpty }
            resolvedSpecialMatches = TitleDetailSpecialMatcher.match(
                files: specialsGroup.episodes,
                episodes: season0Details.episodes,
                expectedSeasonCount: expectedCount,
                seriesTitles: seriesTitles
            )
        } else {
            resolvedSpecialMatches = [:]
        }

        let pointers: [(whole: Int, row: PointerRow)] = eligible.map { item in
            let file = item.file
            let frac = item.normalized
            let remote = resolvedSpecialMatches[file.id]
            var resolvedName: String? = nil
            var remoteStrippedToEmpty = false
            if let rawName = remote?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
                let stripped = TitleDetailSpecialMatcher.stripLeadingFractional(frac, from: rawName)
                if stripped.isEmpty {
                    remoteStrippedToEmpty = true
                } else {
                    resolvedName = stripped
                }
            }
            if resolvedName == nil && !remoteStrippedToEmpty {
                if let localName = file.episodeTitle.map(FlayerDisplayText.sanitized)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !localName.isEmpty {
                    resolvedName = localName
                }
            }
            let baseLabel = FL("特别篇 \(verbatim: frac)")
            let label = resolvedName.map { FL("特别篇 \(verbatim: frac) · \(verbatim: $0)") } ?? baseLabel
            let isMissing = missing.contains(file.id)
            let remaining = TitleDetailFormat.remaining(of: file)
            let status: Status = file.isWatched ? .watched : (remaining.map(Status.remaining) ?? .none)
            let alternates: [TitleDetailRowMenu.Alternate] = file.alternateSources.map { alt in
                TitleDetailRowMenu.Alternate(
                    url: alt.url,
                    label: TitleDetailFormat.sourceName(of: alt.url, drives: drives, volumeName: volumeName)
                )
            }
            let hasLibraryState = !file.allMediaIDs.isEmpty || file.watched || file.isResumable || file.lastPlayed != nil
            var spokenParts: [String] = [baseLabel]
            if let resolvedName { spokenParts.append(resolvedName) }
            spokenParts.append(FL("位于第 \(item.whole) 集之后"))
            if isMissing {
                spokenParts.append(FL("找不到文件"))
            } else if status == .watched {
                spokenParts.append(FL("已看完"))
            } else if let remaining {
                spokenParts.append(remaining)
            }
            let pointer = PointerRow(
                id: file.id,
                label: label,
                fractionalLabel: frac,
                afterEpisode: item.whole,
                status: status,
                isMissing: isMissing,
                isResumable: file.isResumable,
                isWatched: status == .watched,
                canReveal: file.url.isFileURL && !isMissing,
                alternates: alternates,
                canRemoveFromRecent: hasLibraryState,
                hasManualPlacement: file.manualPlacement != nil,
                matchedSpecialNumber: remote?.number,
                accessibilityLabel: spokenParts.joined(separator: FL("，")),
                playAccessibilityLabel: FL("播放 \(verbatim: baseLabel)")
            )
            return (item.whole, pointer)
        }

        var items: [ListItem] = []
        items.reserveCapacity(episodeRows.count + pointers.count)
        var pointerIndex = 0
        for (idx, row) in episodeRows.enumerated() {
            let file = group.episodes[idx]
            if let epStart = file.episode {
                while pointerIndex < pointers.count, pointers[pointerIndex].whole < epStart {
                    items.append(.specialPointer(pointers[pointerIndex].row))
                    pointerIndex += 1
                }
            }
            items.append(.episode(row))
            if let epEnd = file.episodeEnd ?? file.episode {
                while pointerIndex < pointers.count, pointers[pointerIndex].whole <= epEnd {
                    items.append(.specialPointer(pointers[pointerIndex].row))
                    pointerIndex += 1
                }
            }
        }
        while pointerIndex < pointers.count {
            items.append(.specialPointer(pointers[pointerIndex].row))
            pointerIndex += 1
        }
        return items
    }
}

// MARK: - Films

enum TitleDetailFilms {
    struct PartItem: Identifiable, Equatable {
        var id: Int64
        var index: Int
        var title: String
        var isMissing: Bool
    }

    struct MultiPartMetrics: Equatable {
        var totalDuration: Double
        var currentPartIndex: Int
        var currentPart: TitleDetailFile
        var hasProgress: Bool
        var fraction: Double?
        var remainingText: String?
        var isAllWatched: Bool
        var partialMissingCount: Int
        var isDisabledMissing: Bool
    }

    /// Computes combined duration, progress, watched, and partial-missing state for single-file and multi-part folder film units (UI spec §3).
    static func multiPartMetrics(for film: TitleDetailMemberFilm, missing: Set<Int64>) -> MultiPartMetrics {
        let files = film.files.isEmpty ? [film.file] : film.files
        if files.count <= 1 {
            let file = files[0]
            let isMiss = missing.contains(file.id)
            let rem = TitleDetailFormat.remaining(of: file)
            let frac: Double? = (file.isResumable && file.duration > 0) ? min(file.resumePosition / file.duration, 1) : nil
            return MultiPartMetrics(
                totalDuration: max(file.duration, 0),
                currentPartIndex: 0,
                currentPart: file,
                hasProgress: file.isResumable,
                fraction: frac,
                remainingText: rem,
                isAllWatched: file.isWatched,
                partialMissingCount: 0,
                isDisabledMissing: isMiss
            )
        }
        let totalDuration = files.reduce(0.0) { $0 + max($1.duration, 0) }
        let missingCount = files.filter { missing.contains($0.id) }.count
        let last = files[files.count - 1]
        let isAllWatched = last.isWatched
        let currentIndex: Int = {
            if let resumableIdx = files.firstIndex(where: \.isResumable) { return resumableIdx }
            if let unwatchedIdx = files.firstIndex(where: { !$0.isWatched }) { return unwatchedIdx }
            return 0
        }()
        let currentPart = files[currentIndex]
        let elapsedBefore = files.prefix(currentIndex).reduce(0.0) { $0 + max($1.duration, 0) }
        let currentPos = currentPart.isResumable ? currentPart.resumePosition : 0
        let hasProgress = !isAllWatched && (currentIndex > 0 || currentPart.isResumable)
        let fraction: Double? = (hasProgress && totalDuration > 0) ? min((elapsedBefore + currentPos) / totalDuration, 1) : nil
        let remainingSec = hasProgress ? max(totalDuration - (elapsedBefore + currentPos), 0) : 0
        let remainingText = (hasProgress && remainingSec > 0) ? HomeRules.remainingText(seconds: remainingSec) : nil
        let currentIsMissing = missing.contains(currentPart.id)
        let isDisabledMissing = (missingCount == files.count) || (missingCount > 0 && currentIsMissing)
        let partialMissingCount = (!isDisabledMissing && missingCount > 0) ? missingCount : 0
        return MultiPartMetrics(
            totalDuration: totalDuration,
            currentPartIndex: currentIndex,
            currentPart: currentPart,
            hasProgress: hasProgress,
            fraction: fraction,
            remainingText: remainingText,
            isAllWatched: isAllWatched,
            partialMissingCount: partialMissingCount,
            isDisabledMissing: isDisabledMissing
        )
    }

    struct Row: Identifiable, Equatable {
        var id: String
        var fileID: Int64
        var title: String
        var caption: String
        var placementNote: TitleDetailPlacementNote?
        var overview: String?
        var isUnmatched: Bool
        var poster: TMDBDetailImage?
        var progress: Double?
        var status: TitleDetailEpisodes.Status
        var isSelected: Bool
        var isMissing: Bool
        var isResumable: Bool
        var isWatched: Bool
        var canReveal: Bool
        var revealsFolder: Bool = false
        var canRemoveFromRecent: Bool
        var hasManualPlacement: Bool
        var folder: String?
        var parts: [PartItem] = []
        /// Under a poster of the shelf: what matters most (a file that is gone, what is left, else the year and the length), and on a line
        /// of its own what must not be lost behind it (missing parts, the drive).
        var tileCaption = ""
        var tileNote = ""
        var accessibilityLabel: String
        var accessibilityValue: String
    }

    /// Summary under the section header: `4 部 · 已看 1 部`.
    static func summary(films: [TitleDetailMemberFilm]) -> String {
        let watched = films.filter { film in
            if film.files.count > 1 {
                return film.files.last?.isWatched == true
            }
            return film.file.isWatched
        }.count
        return FL("\(films.count) 部 · 已看 \(watched) 部")
    }

    /// Builds film rows for the `剧场版` group in their already-sorted release/part/name order (Decisions 5, 6, 10; UI spec §3).
    static func rows(
        films: [TitleDetailMemberFilm],
        matches: [String: SeriesFilmMatcher.FilmMatchResult],
        movieDetails: [String: TMDBTitleDetails],
        tvDetails: [String: TMDBTitleDetails] = [:],
        selectedFilmKey: String?,
        missing: Set<Int64>,
        drives: any RemoteDriveResolving = RemoteDriveRegistry.live
    ) -> [Row] {
        let activeKey = selectedFilmKey ?? films.first?.id
        return films.map { film in
            let match = matches[film.id]
            let details: TMDBTitleDetails? = match.flatMap { movieDetails[$0.tmdbMovieID] ?? $0.details }
                ?? film.lockedTMDBTVSeriesID.flatMap { tvDetails[$0] }
            let metrics = multiPartMetrics(for: film, missing: missing)
            let file = metrics.currentPart
            let isMissing = metrics.isDisabledMissing
            let isSelected = film.id == activeKey
            let isUnmatched = match == nil && film.lockedTMDBTVSeriesID == nil

            let title: String = {
                if let t = details?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
                if let t = match?.candidate?.title.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
                if let t = film.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
                if let folder = film.unitFolderName?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty { return folder }
                return film.descriptor.fallbackTitle(prefix: TitleDetailText.film)
            }()

            let year = TitleDetailFormat.year(of: details?.releaseDate ?? match?.candidate?.releaseDate) ?? film.matchedYear
            let minutes: Int? = {
                if let m = details?.runtimeMinutes, m > 0 { return m }
                let dur = metrics.totalDuration > 0 ? metrics.totalDuration : file.duration
                if dur > 0 { return max(Int((dur / 60).rounded()), 1) }
                return nil
            }()
            let minutesText = minutes.map { FL("\($0) 分钟") }
            let partsText = film.files.count > 1 ? FL("\(film.files.count) 部分") : nil
            let partialMissingText = metrics.partialMissingCount > 0 ? FL("缺 \(metrics.partialMissingCount) 部分") : nil
            let driveName = (!file.url.isFileURL) ? drives.displayName(of: file.url).flatMap { $0.isEmpty ? nil : $0 } : nil
            let caption = [year.map(String.init), minutesText, partsText, partialMissingText, driveName]
                .compactMap { $0 }.joined(separator: " · ")
            let facts = [year.map(String.init), minutesText, partsText].compactMap { $0 }.joined(separator: " · ")

            let overview: String? = {
                if let text = details?.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
                if let text = match?.candidate?.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
                return nil
            }()

            let remaining = metrics.remainingText
            let status: TitleDetailEpisodes.Status = metrics.isAllWatched
                ? .watched
                : (remaining.map(TitleDetailEpisodes.Status.remaining) ?? .none)
            let progress: Double? = metrics.fraction

            let hasLibraryState = film.files.contains { !$0.allMediaIDs.isEmpty || $0.watched || $0.isResumable || $0.lastPlayed != nil }
            let placementNote = film.placementNote ?? file.placementNote
            let hasManualPlacement = file.manualPlacement != nil || placementNote == .manual

            let partItems: [PartItem] = film.files.count > 1 ? film.files.enumerated().map { idx, part in
                let partNum = idx + 1
                let partTitle: String
                if let dur = TitleDetailFormat.duration(seconds: part.duration) {
                    partTitle = FL("第 \(partNum) 部分 · \(verbatim: dur)")
                } else {
                    partTitle = FL("第 \(partNum) 部分")
                }
                return PartItem(id: part.id, index: partNum, title: partTitle, isMissing: missing.contains(part.id))
            } : []

            // VoiceOver label per UI spec §3: `静默星图的计算，2021 年，48 分钟，4 个部分，剩余 30 分钟，未匹配`
            var a11yParts: [String] = [title]
            if let year { a11yParts.append(FL("\(year) 年")) }
            if let minutesText { a11yParts.append(minutesText) }
            if film.files.count > 1 { a11yParts.append(FL("\(film.files.count) 个部分")) }
            if isMissing {
                a11yParts.append(FL("找不到文件"))
            } else if status == .watched {
                a11yParts.append(FL("已看完"))
            } else if let remaining {
                a11yParts.append(remaining)
            }
            if let partialMissingText { a11yParts.append(partialMissingText) }
            if let placementNote {
                a11yParts.append(TitleDetailPlacementFormat.label(for: placementNote))
            }
            if isUnmatched {
                a11yParts.append(FL("未匹配"))
            }
            let a11yLabel = a11yParts.joined(separator: FL("，"))

            var valueParts: [String] = []
            if isMissing {
                valueParts.append(FL("找不到文件"))
            } else if status == .watched {
                valueParts.append(FL("已看完"))
            } else if let progress, progress > 0 {
                valueParts.append(FL("已看 \(FlayerL10n.percent(progress))"))
                if let remaining { valueParts.append(remaining) }
            }

            return Row(
                id: film.id,
                fileID: file.id,
                title: title,
                caption: caption,
                placementNote: placementNote,
                overview: overview,
                isUnmatched: isUnmatched,
                poster: details?.poster ?? match?.candidate?.poster,
                progress: progress,
                status: status,
                isSelected: isSelected,
                isMissing: isMissing,
                isResumable: metrics.hasProgress,
                isWatched: status == .watched,
                canReveal: file.url.isFileURL && !isMissing,
                revealsFolder: film.unitFolderName != nil && film.files.count > 1,
                canRemoveFromRecent: hasLibraryState,
                hasManualPlacement: hasManualPlacement,
                folder: TitleDetailFormat.secondaryLocation(of: file.url, drives: drives),
                parts: partItems,
                tileCaption: isMissing ? FL("找不到文件") : status == .watched ? facts : remaining ?? facts,
                tileNote: [partialMissingText, driveName].compactMap { $0 }.joined(separator: " · "),
                accessibilityLabel: a11yLabel,
                accessibilityValue: valueParts.joined(separator: ", ")
            )
        }
    }

    static func playLabel(for row: Row) -> String { FL("播放 \(verbatim: row.title)") }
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

// MARK: - Special matcher

/// Pure, stateless four-tier matcher joining Home `.specials` files to TMDB Season 0 episodes.
/// Structured as a pipeline of candidate-edge tiers resolved with strict 1-to-1 and ambiguity invariants so additional
/// tiers can be appended later without altering existing resolution guarantees.
enum TitleDetailSpecialMatcher {
    struct CandidateEdge: Equatable, Sendable {
        var fileID: Int64
        var episodeNumber: Int
        var score: Double
    }

    struct ResolutionRule: Equatable, Sendable {
        /// Minimum score lead over a runner-up candidate for the same file (one-to-many guard).
        var perFileMargin: Double
        /// Minimum score lead over a competing file for the same TMDB episode (many-to-one guard).
        var perEpisodeMargin: Double
        /// Minimum score required whenever a file or episode has >= 2 competing edges to disambiguate.
        var disambiguationFloor: Double = 0
        /// When true, a file that strictly loses a contested episode to a higher-scoring file may re-evaluate its
        /// remaining unclaimed candidates in a subsequent pass.
        var allowsReassignment: Bool = false
    }

    struct TitleSignature: Sendable {
        var folded: String
        var norm: String
        var digits: [String]
        var installment: String?
    }

    struct PreparedEpisode: Sendable {
        var episode: TMDBEpisodeDetails
        var fractionalTokens: Set<String>
        var primaryForms: [TitleSignature]
        var segmentForms: [TitleSignature]
    }

    struct Context: Sendable {
        var files: [TitleDetailFile]
        var episodes: [TMDBEpisodeDetails]
        var expectedSeasonCount: Int?
        var seriesTitles: [String]
        var medianEpisodeSeconds: Double?
        var manualMatches: [Int64: Int]
        let foldedSeriesTitles: [String]
        let preparedFilesByID: [Int64: TitleSignature]
        let preparedEpisodesByNumber: [Int: PreparedEpisode]

        init(files: [TitleDetailFile], episodes: [TMDBEpisodeDetails], expectedSeasonCount: Int?, seriesTitles: [String],
             medianEpisodeSeconds: Double? = nil, manualMatches: [Int64: Int] = [:]) {
            self.files = files
            self.episodes = episodes
            self.expectedSeasonCount = expectedSeasonCount
            self.seriesTitles = seriesTitles
            self.medianEpisodeSeconds = medianEpisodeSeconds
            self.manualMatches = manualMatches

            var fileSigs: [Int64: TitleSignature] = [:]
            fileSigs.reserveCapacity(files.count)
            var hasFractionalFile = false
            for file in files {
                if file.fractionalEpisode != nil { hasFractionalFile = true }
                guard let rawTitle = file.episodeTitle,
                      !rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let sig = TitleDetailSpecialMatcher.titleSignature(rawTitle),
                      TitleDetailSpecialMatcher.isUsableNormalizedTitle(sig.norm) else { continue }
                fileSigs[file.id] = sig
            }
            self.preparedFilesByID = fileSigs

            let needsEpisodeSignatures = !fileSigs.isEmpty
            let foldedSeries: [String]
            if needsEpisodeSignatures {
                foldedSeries = seriesTitles
                    .map { TitleDetailSpecialMatcher.foldTitle($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .sorted { $0.count > $1.count }
            } else {
                foldedSeries = []
            }
            self.foldedSeriesTitles = foldedSeries

            var epMap: [Int: PreparedEpisode] = [:]
            if needsEpisodeSignatures || hasFractionalFile {
                epMap.reserveCapacity(episodes.count)
                for episode in episodes where epMap[episode.number] == nil {
                    epMap[episode.number] = TitleDetailSpecialMatcher.prepareEpisode(
                        episode,
                        foldedSeriesTitles: foldedSeries,
                        computeSignatures: needsEpisodeSignatures
                    )
                }
            }
            self.preparedEpisodesByNumber = epMap
        }
    }

    struct State: Sendable {
        var assigned: [Int64: TMDBEpisodeDetails] = [:]
        var claimedEpisodes: Set<Int> = []

        func remainingFiles(from files: [TitleDetailFile]) -> [TitleDetailFile] {
            files.filter { assigned[$0.id] == nil }
        }

        func unclaimedEpisodes(from episodes: [TMDBEpisodeDetails]) -> [TMDBEpisodeDetails] {
            episodes.filter { !claimedEpisodes.contains($0.number) }
        }
    }

    struct Tier: Sendable {
        var rule: ResolutionRule
        var candidates: @Sendable (Context, State) -> [CandidateEdge]
    }

    private struct EdgeKey: Hashable {
        var fileID: Int64
        var episodeNumber: Int
    }

    static let defaultTiers: [Tier] = [
        manualMatchTier,
        explicitNumberTier,
        fractionalNumberTier,
        episodeTitleTier,
        soleSpecialTier,
        lengthTier,
    ]

    static func match(
        files: [TitleDetailFile],
        episodes: [TMDBEpisodeDetails],
        expectedSeasonCount: Int?,
        seriesTitles: [String],
        medianEpisodeSeconds: Double? = nil,
        manualMatches: [Int64: Int] = [:],
        tiers: [Tier] = defaultTiers
    ) -> [Int64: TMDBEpisodeDetails] {
        // Removing conflicting rows must never turn the last valid number into "the only special".
        let originalCount = episodes.count
        let episodes = SeriesFilmMatcher.unambiguousSpecials(episodes)
        guard !files.isEmpty, !episodes.isEmpty else { return [:] }
        let context = Context(
            files: files,
            episodes: episodes,
            expectedSeasonCount: episodes.count < originalCount
                ? max(originalCount, expectedSeasonCount ?? 0) : expectedSeasonCount,
            seriesTitles: seriesTitles,
            medianEpisodeSeconds: medianEpisodeSeconds,
            manualMatches: manualMatches
        )
        let episodesByNumber = Dictionary(uniqueKeysWithValues: episodes.map { ($0.number, $0) })
        var state = State()
        for tier in tiers {
            let edges = tier.candidates(context, state)
            resolveTier(edges: edges, rule: tier.rule, episodesByNumber: episodesByNumber, state: &state)
        }
        return state.assigned
    }

    /// Resolves one tier's candidate edges in batch rounds so output is strictly 1-to-1 and invariant under any
    /// permutation of `files` or `episodes`.
    static func resolveTier(
        edges: [CandidateEdge],
        rule: ResolutionRule,
        episodesByNumber: [Int: TMDBEpisodeDetails],
        state: inout State
    ) {
        guard !edges.isEmpty else { return }
        var bestByPair: [EdgeKey: Double] = [:]
        for edge in edges {
            guard state.assigned[edge.fileID] == nil,
                  !state.claimedEpisodes.contains(edge.episodeNumber),
                  episodesByNumber[edge.episodeNumber] != nil else { continue }
            let key = EdgeKey(fileID: edge.fileID, episodeNumber: edge.episodeNumber)
            if let existing = bestByPair[key] {
                if edge.score > existing { bestByPair[key] = edge.score }
            } else {
                bestByPair[key] = edge.score
            }
        }
        guard !bestByPair.isEmpty else { return }

        var byFile: [Int64: [(episodeNumber: Int, score: Double)]] = [:]
        for (key, score) in bestByPair {
            byFile[key.fileID, default: []].append((key.episodeNumber, score))
        }

        var ambiguousFiles = Set<Int64>()
        var contestedEpisodes = Set<Int>()
        let eps = 1e-9

        while true {
            var preferredByEpisode: [Int: [(fileID: Int64, score: Double)]] = [:]
            var newlyBlocked = false
            for (fileID, candidates) in byFile {
                guard state.assigned[fileID] == nil, !ambiguousFiles.contains(fileID) else { continue }
                let live = candidates.filter {
                    !state.claimedEpisodes.contains($0.episodeNumber) && !contestedEpisodes.contains($0.episodeNumber)
                }
                guard !live.isEmpty else { continue }
                if live.count == 1 {
                    let only = live[0]
                    preferredByEpisode[only.episodeNumber, default: []].append((fileID, only.score))
                } else {
                    let sorted = live.sorted { $0.score > $1.score }
                    let top = sorted[0]
                    let second = sorted[1]
                    if top.score + eps >= rule.disambiguationFloor,
                       top.score - second.score + eps >= rule.perFileMargin {
                        preferredByEpisode[top.episodeNumber, default: []].append((fileID, top.score))
                    } else {
                        ambiguousFiles.insert(fileID)
                        newlyBlocked = true
                    }
                }
            }

            var progressed = false
            for (episodeNumber, contenders) in preferredByEpisode {
                guard let episode = episodesByNumber[episodeNumber] else { continue }
                if contenders.count == 1 {
                    let winner = contenders[0]
                    state.assigned[winner.fileID] = episode
                    state.claimedEpisodes.insert(episodeNumber)
                    progressed = true
                } else {
                    let sorted = contenders.sorted { $0.score > $1.score }
                    let top = sorted[0]
                    let second = sorted[1]
                    if top.score + eps >= rule.disambiguationFloor,
                       top.score - second.score + eps >= rule.perEpisodeMargin {
                        state.assigned[top.fileID] = episode
                        state.claimedEpisodes.insert(episodeNumber)
                        progressed = true
                    } else {
                        contestedEpisodes.insert(episodeNumber)
                        for contender in contenders where top.score - contender.score + eps < rule.perEpisodeMargin {
                            ambiguousFiles.insert(contender.fileID)
                        }
                        progressed = true
                    }
                }
            }

            if !rule.allowsReassignment || (!progressed && !newlyBlocked) {
                break
            }
        }
    }

    // MARK: Built-in tiers

    /// Tier 0: explicit hand-picked TMDB Season 0 episode number from `media_placement.tmdb_ref` (Decisions 4, 8).
    static let manualMatchTier = Tier(
        rule: ResolutionRule(perFileMargin: 0.1, perEpisodeMargin: 0.1, disambiguationFloor: 0, allowsReassignment: false),
        candidates: { context, state in
            guard !context.manualMatches.isEmpty else { return [] }
            let unclaimed = Set(state.unclaimedEpisodes(from: context.episodes).map(\.number))
            var edges: [CandidateEdge] = []
            for file in state.remainingFiles(from: context.files) {
                guard let chosen = context.manualMatches[file.id], unclaimed.contains(chosen) else { continue }
                edges.append(CandidateEdge(fileID: file.id, episodeNumber: chosen, score: 1.0))
            }
            return edges
        }
    )

    /// Tier 1: explicit integer special episode number (`file.episode == ep.number`).
    static let explicitNumberTier = Tier(
        rule: ResolutionRule(perFileMargin: 0.1, perEpisodeMargin: 0.1, disambiguationFloor: 0, allowsReassignment: false),
        candidates: { context, state in
            let unclaimed = Set(state.unclaimedEpisodes(from: context.episodes).map(\.number))
            var edges: [CandidateEdge] = []
            for file in state.remainingFiles(from: context.files) {
                guard let number = file.episode, unclaimed.contains(number) else { continue }
                let score = TitleDetailFormat.isRange(file) ? 0.5 : 1.0
                edges.append(CandidateEdge(fileID: file.id, episodeNumber: number, score: score))
            }
            return edges
        }
    )

    /// Tier 2: canonical fractional episode number (`file.fractionalEpisode`) matched against standalone decimal tokens in TMDB names.
    static let fractionalNumberTier = Tier(
        rule: ResolutionRule(perFileMargin: 0.15, perEpisodeMargin: 0.15, disambiguationFloor: 0.70, allowsReassignment: false),
        candidates: { context, state in
            let remaining = state.remainingFiles(from: context.files).filter { $0.fractionalEpisode != nil }
            guard !remaining.isEmpty else { return [] }
            let unclaimedPrepared: [PreparedEpisode] = state.unclaimedEpisodes(from: context.episodes).compactMap { ep in
                guard let prepared = context.preparedEpisodesByNumber[ep.number], !prepared.fractionalTokens.isEmpty else { return nil }
                return prepared
            }
            guard !unclaimedPrepared.isEmpty else { return [] }
            var edges: [CandidateEdge] = []
            for file in remaining {
                guard let frac = file.fractionalEpisode else { continue }
                let localSig = context.preparedFilesByID[file.id]
                for prepared in unclaimedPrepared where prepared.fractionalTokens.contains(frac) {
                    let sim: Double
                    if let localSig {
                        sim = scoreEpisodeTitle(local: localSig, prepared: prepared, minimumFuzzy: 0.0, requireFuzzyLength: false) ?? 0
                    } else {
                        sim = 0
                    }
                    edges.append(CandidateEdge(fileID: file.id, episodeNumber: prepared.episode.number, score: sim))
                }
            }
            return edges
        }
    )

    /// Tier 3: cleaned episode title (`file.episodeTitle`) matched against full, stripped, or segmented TMDB names.
    static let episodeTitleTier = Tier(
        rule: ResolutionRule(perFileMargin: 0.05, perEpisodeMargin: 0.05, disambiguationFloor: 0, allowsReassignment: true),
        candidates: { context, state in
            let remaining = state.remainingFiles(from: context.files)
            let unclaimed = state.unclaimedEpisodes(from: context.episodes)
            guard !remaining.isEmpty, !unclaimed.isEmpty else { return [] }
            var edges: [CandidateEdge] = []
            for file in remaining {
                guard let localSig = context.preparedFilesByID[file.id] else { continue }
                for episode in unclaimed {
                    guard let prepared = context.preparedEpisodesByNumber[episode.number],
                          !prepared.primaryForms.isEmpty else { continue }
                    // A fractional file never pairs with a TMDB special carrying a different fractional number.
                    if let frac = file.fractionalEpisode,
                       !prepared.fractionalTokens.isEmpty,
                       !prepared.fractionalTokens.contains(frac) {
                        continue
                    }
                    if let score = scoreEpisodeTitle(local: localSig, prepared: prepared, minimumFuzzy: 0.85, requireFuzzyLength: true) {
                        edges.append(CandidateEdge(fileID: file.id, episodeNumber: episode.number, score: score))
                    }
                }
            }
            return edges
        }
    )

    /// Tier 4: "the only special" — fires strictly when 1 local file without conflicting identity meets 1 TMDB Season 0 entry.
    static let soleSpecialTier = Tier(
        rule: ResolutionRule(perFileMargin: 0.1, perEpisodeMargin: 0.1, disambiguationFloor: 0, allowsReassignment: false),
        candidates: { context, state in
            guard context.files.count == 1,
                  context.episodes.count == 1,
                  (context.expectedSeasonCount ?? 1) <= 1,
                  let file = context.files.first,
                  let episode = context.episodes.first,
                  state.assigned[file.id] == nil,
                  !state.claimedEpisodes.contains(episode.number),
                  file.episode == nil,
                  file.fractionalEpisode == nil,
                  file.episodeTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else {
                return []
            }
            return [CandidateEdge(fileID: file.id, episodeNumber: episode.number, score: 1.0)]
        }
    )

    /// Tier 5: length fallback (Decision 3) — unique match against an unclaimed TMDB Season 0 runtime within
    /// ±3 min / ±3%, excluding runtimes within ±3 min of the regular episode length.
    static let lengthTier = Tier(
        rule: ResolutionRule(perFileMargin: 0.5, perEpisodeMargin: 0.5, disambiguationFloor: 0, allowsReassignment: false),
        candidates: { context, state in
            let remaining = state.remainingFiles(from: context.files).filter {
                $0.duration > 0 && !TitleDetailFormat.isRange($0)
            }
            guard !remaining.isEmpty else { return [] }
            let unclaimed = state.unclaimedEpisodes(from: context.episodes).filter { ep in
                guard let runtime = ep.runtimeMinutes, runtime > 0 else { return false }
                if let median = context.medianEpisodeSeconds, median > 0 {
                    let epSeconds = Double(runtime) * 60.0
                    if abs(epSeconds - median) <= SeriesFilmMatcher.minimumToleranceSeconds { return false }
                }
                return true
            }
            guard !unclaimed.isEmpty else { return [] }
            var edges: [CandidateEdge] = []
            for file in remaining {
                for ep in unclaimed {
                    guard let runtime = ep.runtimeMinutes,
                          SeriesFilmMatcher.durationsMatch(fileSeconds: file.duration, candidateMinutes: runtime) else { continue }
                    edges.append(CandidateEdge(fileID: file.id, episodeNumber: ep.number, score: 1.0))
                }
            }
            return edges
        }
    )

    // MARK: Token & title helpers

    private static let traditionalToSimplified = StringTransform("Hant-Hans")
    private static let fractionalTokenRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9.vV])(\d{1,3})\.([1-9]\d?)(?![0-9.a-zA-Z])"#
    )
    private static let leadingFractionalStripRegex = try! NSRegularExpression(
        pattern: #"^(?:第\s*|(?:episode|ep|e)(?:\.\s*|\s*))?0*(\d{1,3})\.([1-9]\d?)(?![0-9.a-zA-Z])(?:\s*[集话話回])?(?:\s*[:：\-–—/·・、.]\s*|\s+|$|(?=[\p{Han}\p{Hiragana}\p{Katakana}(\[【「『]))"#,  // l10n-ignore: title matching vocabulary, never shown
        options: [.caseInsensitive]
    )
    private static let leadingSpecialKeywordRegex = try! NSRegularExpression(
        pattern: #"^(?:ovas?|oad|sp|specials?|特别篇|总集篇|番外篇|番外|特典)(?:\s*[:：\-–—/·・、]\s*|\s+)"#,  // l10n-ignore: title matching vocabulary, never shown
        options: [.caseInsensitive]
    )
    private static let trailingSpecialKeywordRegex = try! NSRegularExpression(
        pattern: #"(?:\s*[:：\-–—/·・、]\s*|\s+)(?:ovas?|oad|sp|specials?|特别篇|总集篇|番外篇|番外|特典)$"#,  // l10n-ignore: title matching vocabulary, never shown
        options: [.caseInsensitive]
    )
    private static let segmentSplitRegex = try! NSRegularExpression(
        pattern: #"(?:\s*[:：/]\s*|\s+[\-–—]\s+)"#  // l10n-ignore: subtitle segment delimiters
    )
    private static let cjkMultiPartRegex = try! NSRegularExpression(
        pattern: #"(前篇|上篇|上卷|上集|中篇|中卷|中集|后篇|下篇|下卷|下集)(?=$|[\s:：\-–—/·・、)\]）】」』])"#  // l10n-ignore: title matching vocabulary, never shown
    )
    private static let cjkDelimitedPartRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s:：\-–—/·・、(\[（【「『])([上中下])(?=$|[\s:：\-–—/·・、)\]）】」』])"#  // l10n-ignore: title matching vocabulary, never shown
    )
    private static let cjkNumberedPartRegex = try! NSRegularExpression(
        pattern: #"第\s*([0-9]{1,2}|[一二两三四五六七八九十]{1,3})\s*[部篇集话回卷]"#  // l10n-ignore: title matching vocabulary, never shown
    )
    private static let englishPartRegex = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s:：\-–—/(\[]))(?:part|pt)\.?\s*([0-9]{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|xx|xix|xviii|xvii|xvi|xv|xiv|xiii|xii|xi|x|ix|viii|vii|vi|v|iv|iii|ii|i)(?=$|[\s:：\-–—/)\]])"#  // l10n-ignore: title matching vocabulary, never shown
    )
    private static let romanNumeralRegex = try! NSRegularExpression(
        pattern: #"(?<=[\s:：\-–—/(\[])(xx|xix|xviii|xvii|xvi|xv|xiv|xiii|xii|xi|x|ix|viii|vii|vi|v|iv|iii|ii)(?=$|[\s:：\-–—/)\]])"#  // l10n-ignore: title matching vocabulary, never shown
    )
    private static let trailingRomanIRegex = try! NSRegularExpression(
        pattern: #"(?<=[\s:：\-–—/(\[])(i)(?=$|[\s)\]])"#  // l10n-ignore: title matching vocabulary, never shown
    )

    private static let genericSpecialTitles: Set<String> = [
        "ova", "oad", "ovas", "sp", "special", "specials", "recap", "extra", "extras",
        "pv", "cm", "ncop", "nced",
        "特别篇", "总集篇", "番外", "番外篇", "特典",  // l10n-ignore: title matching vocabulary, never shown
    ]
    private static let partWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "i": 1, "ii": 2, "iii": 3, "iv": 4, "v": 5, "vi": 6, "vii": 7, "viii": 8, "ix": 9, "x": 10,
        "xi": 11, "xii": 12, "xiii": 13, "xiv": 14, "xv": 15, "xvi": 16, "xvii": 17, "xviii": 18, "xix": 19, "xx": 20,
    ]
    private static let chinesePartDigits: [Character: Int] = [
        "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,  // l10n-ignore: title matching vocabulary, never shown
    ]

    /// Extracts canonical standalone decimal episode tokens from a TMDB episode name after NFKC folding.
    static func extractFractionalTokens(from text: String) -> [String] {
        let folded = text.precomposedStringWithCompatibilityMapping
        let range = NSRange(folded.startIndex..., in: folded)
        var tokens: [String] = []
        for match in fractionalTokenRegex.matches(in: folded, range: range) {
            guard let wholeRange = Range(match.range(at: 1), in: folded),
                  let fracRange = Range(match.range(at: 2), in: folded),
                  let canonical = MediaTitleParser.canonicalFractionalEpisode(
                    whole: String(folded[wholeRange]),
                    fraction: String(folded[fracRange])
                  ) else { continue }
            if !tokens.contains(canonical) { tokens.append(canonical) }
        }
        return tokens
    }

    /// Strips a redundant leading fractional episode token (e.g. `"8.5 "`, `"08.5："`, `"8.5 - "`) from a matched TMDB name.
    static func stripLeadingFractional(_ fractional: String, from rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let folded = trimmed.precomposedStringWithCompatibilityMapping
        let range = NSRange(folded.startIndex..., in: folded)
        guard let match = leadingFractionalStripRegex.firstMatch(in: folded, range: range),
              let wholeRange = Range(match.range(at: 1), in: folded),
              let fracRange = Range(match.range(at: 2), in: folded),
              MediaTitleParser.canonicalFractionalEpisode(whole: String(folded[wholeRange]), fraction: String(folded[fracRange])) == fractional,
              let fullRange = Range(match.range, in: folded) else {
            return trimmed
        }
        return String(folded[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value)
            || (0xF900...0xFAFF).contains(scalar.value)
            || (0x20000...0x2FA1F).contains(scalar.value)
    }

    private static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value)
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            isIdeograph(scalar) || isKana(scalar) || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    private static func foldTitle(_ text: String) -> String {
        var folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        let hasHanzi = folded.unicodeScalars.contains(where: isIdeograph)
        if hasHanzi {
            folded = folded.applyingTransform(traditionalToSimplified, reverse: false) ?? folded
            if folded.contains("の") {  // l10n-ignore: title matching vocabulary, never shown
                let hasOtherKana = folded.unicodeScalars.contains { isKana($0) && $0.value != 0x306E }
                if !hasOtherKana {
                    folded = folded.replacingOccurrences(of: "の", with: "之")  // l10n-ignore: title matching vocabulary, never shown
                }
            }
        }
        var kept = String.UnicodeScalarView()
        var lastWasLatin = false
        for scalar in folded.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark, lastWasLatin { continue }
            kept.append(scalar)
            lastWasLatin = scalar.value < 0x0250
        }
        return String(kept).precomposedStringWithCanonicalMapping
    }

    static func normalizeTitle(_ text: String) -> String {
        normalizeFolded(foldTitle(text))
    }

    private static func normalizeFolded(_ folded: String) -> String {
        var parts: [String] = []
        var current = ""
        for character in folded {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        if parts.count > 1, parts[0] == "the" { parts.removeFirst() }
        return parts.joined()
    }

    private static func isUsableNormalizedTitle(_ norm: String) -> Bool {
        guard !norm.isEmpty else { return false }
        if norm.allSatisfy({ $0.isASCII && $0.isNumber }) { return false }
        if genericSpecialTitles.contains(norm) { return false }
        return containsCJK(norm) ? norm.count >= 2 : norm.count >= 4
    }

    private static func meetsFuzzyLength(_ norm: String) -> Bool {
        containsCJK(norm) ? norm.count >= 4 : norm.count >= 6
    }

    private static func digitRuns(in text: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for character in text {
            if character.isASCII, character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    private static func parsePartValue(_ text: String) -> Int? {
        if let n = Int(text) { return n }
        if let n = partWords[text] { return n }
        guard text.allSatisfy({ chinesePartDigits[$0] != nil || $0 == "十" }) else { return nil }  // l10n-ignore: title matching vocabulary, never shown
        if let ten = text.firstIndex(of: "十") {  // l10n-ignore: title matching vocabulary, never shown
            let tens = text[..<ten], ones = text[text.index(after: ten)...]
            guard tens.count <= 1, ones.count <= 1, !ones.contains("十") else { return nil }  // l10n-ignore: title matching vocabulary, never shown
            return (tens.first.flatMap { chinesePartDigits[$0] } ?? 1) * 10 + (ones.first.flatMap { chinesePartDigits[$0] } ?? 0)
        }
        return text.count == 1 ? chinesePartDigits[text.first!] : nil
    }

    private static func installmentMarker(in folded: String) -> String? {
        let range = NSRange(folded.startIndex..., in: folded)
        if let match = cjkMultiPartRegex.firstMatch(in: folded, range: range),
           let r = Range(match.range(at: 1), in: folded) {
            switch String(folded[r]) {
            case "前篇", "上篇", "上卷", "上集": return "cjk:1"  // l10n-ignore: title matching vocabulary, never shown
            case "中篇", "中卷", "中集": return "cjk:2"  // l10n-ignore: title matching vocabulary, never shown
            case "后篇", "下篇", "下卷", "下集": return "cjk:3"  // l10n-ignore: title matching vocabulary, never shown
            default: break
            }
        }
        if let match = cjkDelimitedPartRegex.firstMatch(in: folded, range: range),
           let r = Range(match.range(at: 1), in: folded) {
            switch String(folded[r]) {
            case "上": return "cjk:1"  // l10n-ignore: title matching vocabulary, never shown
            case "中": return "cjk:2"  // l10n-ignore: title matching vocabulary, never shown
            case "下": return "cjk:3"  // l10n-ignore: title matching vocabulary, never shown
            default: break
            }
        }
        if let match = cjkNumberedPartRegex.firstMatch(in: folded, range: range),
           let r = Range(match.range(at: 1), in: folded),
           let value = parsePartValue(String(folded[r])) {
            return "part:\(value)"
        }
        if let match = englishPartRegex.firstMatch(in: folded, range: range),
           let r = Range(match.range(at: 1), in: folded),
           let value = parsePartValue(String(folded[r])) {
            return "part:\(value)"
        }
        if let match = romanNumeralRegex.firstMatch(in: folded, range: range),
           let r = Range(match.range(at: 1), in: folded),
           let value = partWords[String(folded[r])] {
            return "roman:\(value)"
        }
        if trailingRomanIRegex.firstMatch(in: folded, range: range) != nil {
            return "roman:1"
        }
        return nil
    }

    private static func titleSignature(_ rawText: String) -> TitleSignature? {
        let folded = foldTitle(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty else { return nil }
        let norm = normalizeFolded(folded)
        guard !norm.isEmpty else { return nil }
        return TitleSignature(
            folded: folded,
            norm: norm,
            digits: digitRuns(in: norm),
            installment: installmentMarker(in: folded)
        )
    }

    private static func signaturesAgree(_ a: TitleSignature, _ b: TitleSignature) -> Bool {
        guard a.digits == b.digits, a.installment == b.installment else { return false }
        if a.norm != b.norm,
           let lastA = a.norm.last, let lastB = b.norm.last,
           lastA != lastB,
           "上中下".contains(lastA), "上中下".contains(lastB) {  // l10n-ignore: title matching vocabulary, never shown
            return false
        }
        return true
    }

    private static func stripCandidateNoise(_ foldedName: String, foldedSeriesTitles: [String]) -> String? {
        var work = foldedName.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<4 {
            let before = work
            for series in foldedSeriesTitles where work.hasPrefix(series) && work.count > series.count {
                let tail = work[work.index(work.startIndex, offsetBy: series.count)...]
                if let first = tail.first, first.isWhitespace || ":：-–—/·・、".contains(first) {  // l10n-ignore: separator punctuation
                    work = tail.drop(while: { $0.isWhitespace || ":：-–—/·・、".contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)  // l10n-ignore: separator punctuation
                    break
                }
            }
            let leadFracRange = NSRange(work.startIndex..., in: work)
            if let match = leadingFractionalStripRegex.firstMatch(in: work, range: leadFracRange),
               let wholeRange = Range(match.range(at: 1), in: work),
               let fracRange = Range(match.range(at: 2), in: work),
               MediaTitleParser.canonicalFractionalEpisode(whole: String(work[wholeRange]), fraction: String(work[fracRange])) != nil,
               let fullRange = Range(match.range, in: work) {
                work = String(work[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let leadKwRange = NSRange(work.startIndex..., in: work)
            if let match = leadingSpecialKeywordRegex.firstMatch(in: work, range: leadKwRange),
               let fullRange = Range(match.range, in: work) {
                work = String(work[fullRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let trailKwRange = NSRange(work.startIndex..., in: work)
            if let match = trailingSpecialKeywordRegex.firstMatch(in: work, range: trailKwRange),
               let fullRange = Range(match.range, in: work) {
                work = String(work[..<fullRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if work == before { break }
        }
        return work.isEmpty ? nil : work
    }

    private static func splitSegments(_ foldedName: String) -> [String] {
        let range = NSRange(foldedName.startIndex..., in: foldedName)
        let matches = segmentSplitRegex.matches(in: foldedName, range: range)
        guard !matches.isEmpty else { return [] }
        var segments: [String] = []
        var cursor = foldedName.startIndex
        for match in matches {
            guard let r = Range(match.range, in: foldedName) else { continue }
            let part = String(foldedName[cursor..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { segments.append(part) }
            cursor = r.upperBound
        }
        let tail = String(foldedName[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { segments.append(tail) }
        return segments.count >= 2 ? segments : []
    }

    private static func levenshteinSimilarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var row = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            previous = row
        }
        return 1.0 - Double(previous[y.count]) / Double(max(x.count, y.count))
    }

    private static func prepareEpisode(
        _ episode: TMDBEpisodeDetails,
        foldedSeriesTitles: [String],
        computeSignatures: Bool
    ) -> PreparedEpisode {
        guard let rawName = episode.name,
              !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return PreparedEpisode(episode: episode, fractionalTokens: [], primaryForms: [], segmentForms: [])
        }
        let fractionalTokens = Set(extractFractionalTokens(from: rawName))
        guard computeSignatures, let fullSig = titleSignature(rawName) else {
            return PreparedEpisode(episode: episode, fractionalTokens: fractionalTokens, primaryForms: [], segmentForms: [])
        }
        var primaryForms: [TitleSignature] = [fullSig]
        if let strippedRaw = stripCandidateNoise(fullSig.folded, foldedSeriesTitles: foldedSeriesTitles),
           strippedRaw != fullSig.folded,
           let strippedSig = titleSignature(strippedRaw),
           isUsableNormalizedTitle(strippedSig.norm) {
            primaryForms.append(strippedSig)
        }
        var segmentForms: [TitleSignature] = []
        for segRaw in splitSegments(fullSig.folded) {
            if let segSig = titleSignature(segRaw), isUsableNormalizedTitle(segSig.norm) {
                segmentForms.append(segSig)
            }
        }
        return PreparedEpisode(
            episode: episode,
            fractionalTokens: fractionalTokens,
            primaryForms: primaryForms,
            segmentForms: segmentForms
        )
    }

    private static func scoreEpisodeTitle(
        local: TitleSignature,
        prepared: PreparedEpisode,
        minimumFuzzy: Double,
        requireFuzzyLength: Bool
    ) -> Double? {
        guard !prepared.primaryForms.isEmpty else { return nil }

        // Rank 1: exact match against full or stripped form.
        for candidate in prepared.primaryForms where signaturesAgree(local, candidate) && local.norm == candidate.norm {
            return 1.0
        }

        // Rank 2: exact match against a subtitle segment.
        for segSig in prepared.segmentForms where signaturesAgree(local, segSig) && local.norm == segSig.norm {
            return 0.95
        }

        // Rank 3: Levenshtein similarity against full or stripped form.
        var bestFuzzy: Double?
        for candidate in prepared.primaryForms where signaturesAgree(local, candidate) {
            if requireFuzzyLength, !(meetsFuzzyLength(local.norm) && meetsFuzzyLength(candidate.norm)) {
                continue
            }
            let sim = levenshteinSimilarity(local.norm, candidate.norm)
            if sim >= minimumFuzzy {
                if let current = bestFuzzy {
                    if sim > current { bestFuzzy = sim }
                } else {
                    bestFuzzy = sim
                }
            }
        }
        return bestFuzzy
    }
}

// MARK: - Film Collection Detail (070-decision §5, UI spec §7)

enum TitleDetailCollection {
    /// Localized label for the menu item that keeps a film or whole collection out of collection folding.
    static var keepOutOfCollectionTitle: String { FL("不并入合集") }

    struct Part: Identifiable, Equatable {
        var id: String
        var title: String
        var year: Int?
        var releaseDate: String?
        var tmdbMovieID: String?
        var film: TitleDetailMemberFilm
        var isUserLocked: Bool
        var isResumable: Bool
        var isWatched: Bool
        var fileCount: Int
        var playbackFile: TitleDetailFile
        var remainingText: String?
    }

    struct PartOption: Identifiable, Hashable {
        var id: String
        var title: String
        var tooltip: String
        var accessibilityLabel: String
    }

    /// Builds owned collection parts ordered by release date ascending (tie-break year, title, id).
    static func parts(from local: TitleDetailLocal, movieDetails: [String: TMDBTitleDetails] = [:]) -> [Part] {
        guard local.isCollection else { return [] }
        let rawParts: [Part] = local.films.map { film in
            let details = film.lockedTMDBMovieID.flatMap { movieDetails[$0] }
            let title: String = {
                if let t = details?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
                if let t = film.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
                return film.file.title
            }()
            let releaseDate: String? = {
                if let d = details?.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { return d }
                if let d = film.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { return d }
                return nil
            }()
            let year = TitleDetailFormat.year(of: releaseDate) ?? film.matchedYear
            let files = film.files.isEmpty ? [film.file] : film.files
            let resumable = files.first(where: \.isResumable)
            let playback = resumable ?? files.first(where: { $0.id == film.file.id }) ?? files[0]
            let isResumable = resumable != nil
            let isWatched = !isResumable && files.contains(where: \.isWatched)
            let remainingText = resumable.flatMap(TitleDetailFormat.remaining(of:))
            return Part(
                id: film.id,
                title: title,
                year: year,
                releaseDate: releaseDate,
                tmdbMovieID: film.lockedTMDBMovieID,
                film: film,
                isUserLocked: film.isUserLocked,
                isResumable: isResumable,
                isWatched: isWatched,
                fileCount: files.count,
                playbackFile: playback,
                remainingText: remainingText
            )
        }
        return rawParts.sorted { lhs, rhs in
            let aDate = sortDate(for: lhs)
            let bDate = sortDate(for: rhs)
            if aDate != bDate { return aDate < bDate }
            let aTitle = lhs.title.lowercased()
            let bTitle = rhs.title.lowercased()
            if aTitle != bTitle { return aTitle < bTitle }
            return lhs.id < rhs.id
        }
    }

    private static func sortDate(for part: Part) -> String {
        if let rd = part.releaseDate, !rd.isEmpty { return rd }
        if let y = part.year { return String(format: "%04d-99-99", y) }
        return "9999-99-99"
    }

    /// Default selected part on opening a collection page (070-decision §5, UI spec §7):
    /// the resumable part (preferring `initialKey` if it is resumable), else the first unwatched part by release date, else the first part.
    static func defaultPartKey(in parts: [Part], initialKey: String? = nil) -> String? {
        if let initialKey, let hit = parts.first(where: { $0.id == initialKey && $0.isResumable }) {
            return hit.id
        }
        if let resumable = parts.first(where: \.isResumable) {
            return resumable.id
        }
        if let firstUnwatched = parts.first(where: { !$0.isWatched }) {
            return firstUnwatched.id
        }
        return parts.first?.id
    }

    /// Segment options for the trailing part picker (UI spec §7): part display title, disambiguated with ` · <year>` when two parts share a title.
    static func partOptions(parts: [Part]) -> [PartOption] {
        var titleCounts: [String: Int] = [:]
        for part in parts { titleCounts[part.title, default: 0] += 1 }
        return parts.map { part in
            let label: String
            if (titleCounts[part.title] ?? 0) > 1, let year = part.year {
                label = "\(part.title) · \(year)"
            } else {
                label = part.title
            }
            let spoken: String
            if let year = part.year {
                spoken = part.title + FL("，") + String(year)
            } else {
                spoken = part.title
            }
            return PartOption(id: part.id, title: label, tooltip: spoken, accessibilityLabel: spoken)
        }
    }

    /// Eyebrow for a collection detail page (UI spec §7): `合集 · <collection name> · <year> · <runtime>` (missing parts left out).
    static func eyebrow(collectionName: String?, part: Part, details: TMDBTitleDetails?) -> String {
        var pieces: [String] = [FL("合集")]
        if let name = collectionName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            pieces.append(name)
        }
        if let year = TitleDetailFormat.year(of: details?.releaseDate) ?? part.year {
            pieces.append(String(year))
        }
        if let minutes = details?.runtimeMinutes, let text = TitleDetailFormat.duration(minutes: minutes) {
            pieces.append(text)
        } else if let text = TitleDetailFormat.duration(seconds: part.playbackFile.duration) {
            pieces.append(text)
        }
        return pieces.joined(separator: " · ")
    }

    /// Summary line under the `电影` heading on a collection page (UI spec §7):
    /// `<year> · <N 个 (only if > 1)> · <已看完 | 剩余 N 分钟>`.
    static func summary(part: Part) -> String {
        var pieces: [String] = []
        if let year = part.year { pieces.append(String(year)) }
        if let countText = TitleDetailFiles.countText(part.fileCount) { pieces.append(countText) }
        if part.isWatched {
            pieces.append(FL("已看完"))
        } else if let remaining = part.remainingText {
            pieces.append(remaining)
        }
        return pieces.joined(separator: " · ")
    }

    /// Projects the selected collection part into a single-film `TitleDetailLocal` so views can reuse existing film header,
    /// `TitleDetailFiles.rows`, `TitleDetailCard.primary`/`resume`/`metaLine`, cast, and details without enabling `.series` paths.
    static func selectedPartLocal(from local: TitleDetailLocal, part: Part) -> TitleDetailLocal {
        let files = part.film.files.isEmpty ? [part.film.file] : part.film.files
        return TitleDetailLocal(
            titleKey: part.id,
            displayTitle: part.title,
            year: part.year,
            kind: .film,
            posterFile: part.film.posterFile,
            files: files,
            preferredFileID: part.playbackFile.id,
            pinnedFileID: nil,
            isDrive: false,
            matchedTitle: part.isUserLocked ? part.film.matchedTitle : nil,
            isUserLocked: part.isUserLocked,
            fileExists: { _ in true }
        )
    }
}

// MARK: - The "more" menu of the card (library-tools 7.1)

/// The two items of the card's "…" menu as plain values: which of them exist, and the data the condition reads. The button is absent when
/// there is none (the card is then what it was).
enum TitleDetailToolsMenu {
    enum Item: Hashable, CaseIterable {
        case offlinePrefetch, episodePatterns

        var title: String {
            switch self {
            case .offlinePrefetch: return FL("离线预取…")
            case .episodePatterns: return FL("检测片头片尾…")
            }
        }
    }

    /// What the conditions read.
    struct Facts: Equatable {
        /// The offline prefetch item exists (`OfflinePrefetchPopoverRules.isOffered`).
        var offlineOffered = false
        var patternsOn = false
        var isSeries = false
        /// The page is a drive page (the episode patterns read local files only).
        var isDrive = false
        /// The episodes of the selected group.
        var groupFiles: [TitleDetailFile] = []
    }

    /// The window needs this many episodes without chapters.
    static let minimumEpisodes = 3

    static func items(facts: Facts) -> [Item] {
        var items: [Item] = []
        if facts.offlineOffered { items.append(.offlinePrefetch) }
        if facts.patternsOn, facts.isSeries, !facts.isDrive, knownNoChapterCount(in: facts.groupFiles) >= minimumEpisodes {
            items.append(.episodePatterns)
        }
        return items
    }

    /// The distinct local files of the group whose chapter count is known to be 0. An unknown count (nil) is not 0, and a file that is not
    /// on this Mac or has chapters does not count. Two rows of one file count once (the path decides; the disk is not touched).
    static func knownNoChapterCount(in files: [TitleDetailFile]) -> Int {
        var seen: Set<String> = []
        for file in files where file.url.isFileURL && file.technical.chapterCount == 0 {
            seen.insert(file.url.standardizedFileURL.path)
        }
        return seen.count
    }

    /// The episodes of the group the page shows: the season, related group or unnumbered list that is selected; every file when none is.
    /// The films group holds no episodes.
    static func groupFiles(of local: TitleDetailLocal, selected: TitleDetailSeason.ID?) -> [TitleDetailFile] {
        guard let selected else { return local.files }
        if selected == .films { return [] }
        return local.seasons.first { $0.id == selected }?.episodes ?? []
    }

    static func facts(preferences: FlayerPreferences, local: TitleDetailLocal, selected: TitleDetailSeason.ID?, isDrive: Bool,
                      episodeURL: URL?) -> Facts {
        Facts(offlineOffered: OfflinePrefetchPopoverRules.isOffered(preferences: preferences, kind: local.kind, episodeURL: episodeURL),
              patternsOn: preferences.allowsLocal(.episodePatterns), isSeries: local.kind == .series, isDrive: isDrive,
              groupFiles: groupFiles(of: local, selected: selected))
    }
}

// MARK: - The back pill of a title page

/// The text of the back pill of a title page and its spoken label, by the page the title was opened from (library-tools 7.3).
enum TitleDetailBackLabel {
    static func labels(from page: HomePage) -> (title: String, label: String) {
        switch page {
        // A title is never opened from the settings (`HomeNavigation.pageBehindSettings`).
        case .home, .settings: return (FL("首页"), FL("返回首页"))
        case .recents: return (FL("最近播放"), FL("返回最近播放"))
        case .cinema: return (FL("影院"), FL("返回影院"))
        case .vod: return (FL("影视"), FL("返回影视"))
        case .drives: return (FL("NAS 与媒体库"), FL("返回 NAS 与媒体库"))
        case .live: return (FL("直播"), FL("返回 \(verbatim: FL("直播"))"))
        }
    }
}
