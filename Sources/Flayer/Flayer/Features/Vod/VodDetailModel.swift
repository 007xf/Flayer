import Foundation
import SwiftUI

// The pure rules of the 影视 detail layer (UI spec 1.3): what kind of title it is, the buttons and the line under them, the rows of the
// line list with their status texts, how long lists collapse, the episode buttons with their marks, and the paging of long series.
// No views, no clocks, no network: the views draw what these say, and the rules are tested without a window.

// MARK: - Data

/// Everything the layer is drawn from, as plain values. The live layer builds it from `VodStore`; render fixtures build it directly.
struct VodDetailData: Equatable {
    var title: VodTitle
    /// `ac=detail` is still filling the missing play lists.
    var isLoadingDetail = false
    /// Sources whose detail request failed.
    var detailFailures: [VodSourceFailure] = []
    /// The lines are being probed.
    var isProbing = false
    /// A line switch is reopening playback.
    var isSwitching = false
    /// The latest probe result of each line.
    var probes: [VodLineSelection: VodLineProbeResult] = [:]
    /// The hand-picked line; nil is the automatic choice.
    var manual: VodLineSelection?
    /// The line the store would play now (`VodStore.chosenLine`).
    var chosen: VodLineSelection?
    var watch: VodTitleWatchSummary = .empty
    /// Set when the layer was opened from a remembered item: the source the item came from.
    var origin: VodRememberedOrigin?
    /// nil: neither 追更 nor 开播提醒 shows (the switch is off, or the title cannot be followed).
    var follow: VodFollowButtonModel? = nil
    /// nil: the cinema is off; otherwise whether this title is in it.
    var inCinema: Bool? = nil
    /// The health record of each source, while 源健康度 is on; empty: no mark is drawn.
    var sourceHealth: [UUID: VodSourceHealth] = [:]
    /// nil hides the explanation entirely; an empty array still has an explanation of its own.
    var reasons: [VodLineDecision]?
    var reasonSourceNames: [UUID: String] = [:]
    var thresholds: VodLineThresholds = .none
    var probingSourceIDs: Set<UUID> = []
    var showsPanSouTab = false
    var panSouRevision = 0
    /// The corner button's change (add or remove) is under way.
    var cinemaIsBusy = false
    /// True while searching other enabled sources for additional offers of this title.
    var isFindingMoreSources = false
    /// Number of enabled sources not yet represented on `title.offers`.
    var otherEnabledSourceCount = 0
    /// Live availability; detached previews only carry their supplied lines.
    var fallbackAvailable: Bool? = nil
}

enum VodDetailKind: Equatable {
    case series, film
}

/// The state of the line under the buttons.
enum VodUsingLine: Equatable {
    /// The lines are being measured and none is hand-picked.
    case picking
    case using(source: String, line: String, quality: String?)
    /// Every line failed, or the title has none.
    case unavailable
    /// Nothing to say (the detail is still loading and no line is known).
    case none
}

/// One of the two buttons of the card.
struct VodPlayAction: Equatable {
    var title: String
    /// 1-based episode number; 0 for a film.
    var episode: Int
    /// nil: the library's resume point decides; 0: from the start.
    var startTime: Double?
}

struct VodButtons: Equatable {
    var primary: VodPlayAction
    var secondary: VodPlayAction?
    var isEnabled: Bool
}

// MARK: - Rows of the line list

struct VodLineRowModel: Equatable, Identifiable {
    enum State: Equatable {
        /// Not measured (and not being measured).
        case idle
        case probing
        case ready
        /// Measured, but slow, or with fewer episodes than the title has: the text says so, a glyph marks it.
        case warning
        case failed
    }

    var id: String
    var selection: VodLineSelection
    var title: String
    var subtitle: String
    var state: State
    /// The words of `subtitle` that warn (a slow rating, `只有 n 集`): they are drawn in the warning colour, and the words say it as well.
    var warnings: [String] = []
    var isSelected: Bool
    var isEnabled: Bool
    /// Tooltip with the whole status text, or the reason a failed line did not open.
    var help: String
    /// What a screen reader says after the title.
    var spokenValue: String
}

/// What stands in a source's group where no line row can: a skeleton while its play list loads, or 打不开 when the request failed.
enum VodLinePlaceholder: Equatable {
    case loading
    case failed(reason: String)
}

struct VodLineGroup: Equatable, Identifiable {
    var id: String
    var sourceName: String
    var rows: [VodLineRowModel]
    var placeholder: VodLinePlaceholder?
    /// The source of the group, to look its health mark up.
    var sourceID: UUID? = nil

    /// Rows plus a placeholder count as rows of the section.
    var rowCount: Int { rows.count + (placeholder == nil ? 0 : 1) }
}

/// The automatic-choice row at the head of the section.
struct VodAutoRowModel: Equatable {
    var subtitle: String?
    var isSelected: Bool
    var spokenValue: String
}

/// The lines section, after collapsing.
struct VodLineSection: Equatable {
    var auto: VodAutoRowModel
    var groups: [VodLineGroup]
    /// Lines held back by the collapse (the row 显示全部 n 条线路 shows while this is more than zero).
    var hiddenCount: Int
    /// The total shown on that row.
    var totalCount: Int
    /// 没有其他源有这部片 stands in place of the groups.
    var showsNoOtherSource: Bool
    /// The list is open and longer than the collapsed one: a row to close it again.
    var canCollapse: Bool
}

// MARK: - Episode buttons

struct VodEpisodeModel: Equatable, Identifiable {
    var id: Int { number }
    var number: Int
    /// What the button says: the number, or the name the source gave.
    var text: String
    var isNamed: Bool
    var isWatched: Bool
    var progress: Double?
    /// The episode the primary button points at.
    var isTarget: Bool
    var isEnabled: Bool
    var help: String
    var spokenLabel: String
    var spokenValue: String
    var spokenHint: String?
}

/// The status of a measured line, taken apart for the columns of the title page.
struct VodLineFacts: Equatable {
    var quality: String?
    var speed: String?
    /// What is left of the status after those two.
    var rest = ""
    /// A line that is not measured has one text and no columns.
    var isMeasured: Bool { quality != nil || speed != nil }
}

enum VodDetailRules {
    /// Rows the section shows before 显示全部.
    static let collapsedLineLimit = 6

    // MARK: Layout

    /// Under this inner width of the column (its width less both margins) the card puts the poster above the title, at `posterWidth`.
    static func isCompact(innerWidth: CGFloat) -> Bool { innerWidth < FlayerMetrics.vodDetailCompactBreakpoint }

    /// The inner width of a column `columnWidth` wide.
    static func innerWidth(columnWidth: CGFloat) -> CGFloat { max(columnWidth - FlayerMetrics.homeMargin * 2, 0) }

    /// How wide the plot may be so that it ends before the poster of the ground. A title of 影视 has no still: in a narrow window the plot
    /// would run over the poster's edge. nil when no poster stands there, or when so little is left that the plot is better off crossing it.
    static func wordsWidth(beside frame: RoomLayout.Frame) -> CGFloat? {
        guard let free = RoomGroundMaker.widthBesidePoster(frame) else { return nil }
        return free >= RoomMetrics.vodWordsMinimum ? min(free, RoomMetrics.textColumn) : nil
    }

    /// The least height of the title page's head, whose buttons stand on its lower edge.
    static func headHeight(_ frame: RoomLayout.Frame) -> CGFloat {
        let lifts = frame.size.height >= RoomMetrics.vodHeroLiftFrom && (frame.width == .regular || frame.width == .wide)
        return max(frame.heroBottom + RoomMetrics.titlePageDrop - RoomMetrics.pageTop - (lifts ? RoomMetrics.vodHeroLift : 0), 0)
    }

    /// How far the episode (or the film) to go on with was watched, and what is left of it: its length follows from the place and the share.
    static func heroProgress(_ watch: VodTitleWatchSummary) -> (fraction: Double, remaining: String?)? {
        guard let episode = watch.resumeEpisode, let fraction = watch.progressByEpisode[episode], fraction > 0 else { return nil }
        let left = watch.resumePosition.map { $0 / fraction - $0 } ?? 0
        return (fraction, left > 0 ? HomeRules.remainingText(seconds: left) : nil)
    }

    // MARK: Kind and texts

    static func kind(_ title: VodTitle) -> VodDetailKind { title.isFilm ? .film : .series }

    /// `剧集 · 2024 · 全 24 集`, `电影 · 2021`; the parts that are not known are left out.
    static func eyebrow(_ title: VodTitle) -> String {
        if allSelections(title).isEmpty {
            // A declared season still identifies a series. An empty episode list does not establish a kind by itself.
            if title.season != nil { return title.year.map { FL("剧集 · \($0)") } ?? FL("剧集", context: "series") }
            return title.year.map { String($0) } ?? ""
        }
        switch kind(title) {
        case .film:
            return title.year.map { FL("电影 · \($0)") } ?? FL("电影")
        case .series:
            let total = title.needsDetailLoad ? 0 : title.maxEpisodeCount
            switch (title.year, total > 0) {
            case (let year?, true): return FL("剧集 · \(year) · 全 \(total) 集")
            case (let year?, false): return FL("剧集 · \(year)")
            case (nil, true): return FL("剧集 · 全 \(total) 集")
            case (nil, false): return FL("剧集", context: "series")
            }
        }
    }

    /// The overview, or nil when the source gave none.
    static func overview(_ title: VodTitle) -> String? {
        guard let text = title.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Two bars stand where the overview will be while the detail loads and the search gave none.
    static func showsOverviewSkeleton(_ data: VodDetailData) -> Bool { data.isLoadingDetail && overview(data.title) == nil }

    /// The card's hero text for a screen reader: the title and the eyebrow.
    static func cardLabel(_ title: VodTitle) -> String {
        let metadata = eyebrow(title)
        return metadata.isEmpty ? title.title : title.title + ", " + metadata
    }

    static let followStatusGap = FlayerSpace.sm

    /// The existing source-row gap stays in effect when the follow action has no actual status text.
    static func usingLineTopGap(after follow: VodFollowButtonModel?) -> CGFloat {
        follow.flatMap { VodFollowRules.statusLine($0) } == nil ? FlayerSpace.md : followStatusGap
    }

    // MARK: Lines of a title

    /// The lines that can be played (a line with no episode never is a choice).
    static func playableLines(_ offer: VodOffer) -> [VodPlayLine] { offer.lines.filter { !$0.episodes.isEmpty } }

    static func selection(_ offer: VodOffer, _ line: VodPlayLine) -> VodLineSelection {
        VodLineSelection(sourceID: offer.source.id, vodID: offer.vodID, lineName: line.name, lineIndex: line.index)
    }

    static func allSelections(_ title: VodTitle) -> [VodLineSelection] {
        title.offers.flatMap { offer in playableLines(offer).map { selection(offer, $0) } }
    }

    /// The offer and line a selection names (the same match the store makes: index and name, else the name alone).
    static func resolve(_ selection: VodLineSelection, in title: VodTitle) -> (offer: VodOffer, line: VodPlayLine)? {
        guard let offer = title.offers.first(where: { $0.source.id == selection.sourceID && $0.vodID == selection.vodID }),
              let line = offer.lines.first(where: { $0.index == selection.lineIndex && $0.name == selection.lineName })
                ?? offer.lines.first(where: { $0.name == selection.lineName }) else { return nil }
        return (offer, line)
    }

    /// The name of a line; `线路 1` for a line the source did not name.
    static func lineName(_ line: VodPlayLine) -> String {
        let name = line.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? FL("线路 \(line.index + 1)") : name
    }

    /// `1080p`, `4K`; nil when the height is not known.
    static func quality(height: Int?) -> String? {
        guard let height, height > 0 else { return nil }
        return height >= 2000 ? "4K" : "\(height)p"
    }

    static func quality(of selection: VodLineSelection, in data: VodDetailData) -> String? {
        quality(height: data.probes[selection]?.resolutionHeight)
    }

    // MARK: Availability

    /// Not one line can be played: the detail has loaded, nothing is being measured, and every line either failed or there is none.
    static func hasNoPlayableLine(_ data: VodDetailData) -> Bool {
        guard !data.isLoadingDetail, !data.isProbing else { return false }
        let all = allSelections(data.title)
        if all.isEmpty { return true }
        return all.allSatisfy { data.probes[$0]?.canAttemptPlayback == false }
    }

    /// True when the title actually has parsed stream lines, but every line failed pre-probing:
    /// offers explicit "Try playing anyway" and "Re-probe" recovery instead of dead-locking playback.
    static func canFallbackPlay(_ data: VodDetailData) -> Bool {
        hasNoPlayableLine(data) && (data.fallbackAvailable ?? !allSelections(data.title).isEmpty)
    }

    /// True when the user has additional enabled sources not yet attached to this title.
    static func canFindMoreSources(_ data: VodDetailData) -> Bool {
        !data.isLoadingDetail && data.otherEnabledSourceCount > 0
    }

    /// The chosen line carries the episode (0: the film).
    static func chosenLineHas(_ episode: Int, _ data: VodDetailData) -> Bool {
        guard let chosen = data.chosen, let found = resolve(chosen, in: data.title) else { return false }
        return episode <= 0 ? !found.line.episodes.isEmpty : found.line.episodes.contains { $0.number == episode }
    }

    // MARK: Buttons

    /// The start of an episode played from its own button or the primary button: its resume point when it is the one in progress, the
    /// library's decision when it has some other progress, the start otherwise.
    static func startTime(episode: Int, watch: VodTitleWatchSummary) -> Double? {
        if watch.resumeEpisode == episode, let position = watch.resumePosition, position > 0 { return position }
        if (watch.progressByEpisode[episode] ?? 0) > 0 { return nil }
        return 0
    }

    /// The playback lookup used by explanations even before any line exists, independent of the disabled button's presentation.
    static func seriesPlayEpisode(_ data: VodDetailData) -> Int {
        if let resume = data.watch.resumeEpisode, resume > 0 { return resume }
        if let last = data.watch.watchedEpisodes.max(), last < max(data.title.maxEpisodeCount, 1) { return last + 1 }
        return 1
    }

    static func buttons(_ data: VodDetailData) -> VodButtons {
        guard !allSelections(data.title).isEmpty else {
            return VodButtons(primary: .init(title: FL("播放"), episode: 0, startTime: 0), secondary: nil, isEnabled: false)
        }
        let watch = data.watch
        switch kind(data.title) {
        case .film:
            let resume = watch.resumeEpisode != nil
            let primary = VodPlayAction(title: resume ? FL("继续播放") : FL("播放"), episode: 0,
                                        startTime: resume ? watch.resumePosition : 0)
            let secondary = resume ? VodPlayAction(title: FL("从头播放"), episode: 0, startTime: 0) : nil
            return VodButtons(primary: primary, secondary: secondary, isEnabled: isPlayable(episode: 0, data))
        case .series:
            if let resume = watch.resumeEpisode, resume > 0 {
                let primary = VodPlayAction(title: FL("继续第 \(resume) 集"), episode: resume, startTime: watch.resumePosition)
                let secondary = VodPlayAction(title: FL("从第 1 集播放"), episode: 1, startTime: 0)
                return VodButtons(primary: primary, secondary: secondary, isEnabled: isPlayable(episode: resume, data))
            }
            let next = seriesPlayEpisode(data)
            let primary = VodPlayAction(title: FL("播放第 \(next) 集"), episode: next, startTime: 0)
            return VodButtons(primary: primary, secondary: nil, isEnabled: isPlayable(episode: next, data))
        }
    }

    /// The primary button works unless no line can play: while the lines are still being measured it plays from the line the store would
    /// choose (before any result, the first line), and only a title whose lists have not arrived yet (nothing to play from) waits.
    static func isPlayable(episode: Int, _ data: VodDetailData) -> Bool {
        if hasNoPlayableLine(data) { return false }
        if let chosen = data.chosen, data.probes[chosen]?.canAttemptPlayback != false, chosenLineHas(episode, data) { return true }
        // No line is chosen yet: while the lines are measured any line that carries the episode will do (as `chosenLine` picks the first).
        guard !data.isLoadingDetail else { return false }
        return allSelections(data.title).contains { selection in
            guard data.probes[selection]?.canAttemptPlayback != false, let found = resolve(selection, in: data.title) else { return false }
            return episode <= 0 ? !found.line.episodes.isEmpty : found.line.episodes.contains { $0.number == episode }
        }
    }

    /// The target of the highlight outline on the episode grid: where the primary button goes, once there is something watched.
    static func targetEpisode(_ data: VodDetailData) -> Int? {
        guard showsEpisodes(data) else { return nil }
        let watch = data.watch
        guard watch.resumeEpisode != nil || !watch.watchedEpisodes.isEmpty else { return nil }
        return buttons(data).primary.episode
    }

    /// The top row carries the title and a compact play button once the card's buttons have scrolled under it: `buttonsBottom` is the bottom
    /// edge of the button row measured from the top of the home column.
    static func showsStickyPlay(buttonsBottom: CGFloat) -> Bool { buttonsBottom < FlayerMetrics.homeTopRowHeight }

    // MARK: The line under the buttons

    static func usingLine(_ data: VodDetailData) -> VodUsingLine {
        if hasNoPlayableLine(data) { return .unavailable }
        let waiting = data.isProbing || data.isLoadingDetail
        if waiting, data.manual == nil { return .picking }
        guard let chosen = data.chosen, let found = resolve(chosen, in: data.title) else { return waiting ? .picking : .none }
        return .using(source: found.offer.source.name, line: lineName(found.line), quality: quality(of: chosen, in: data))
    }

    static func usingText(_ using: VodUsingLine) -> String? {
        switch using {
        case .picking: return FL("正在挑选最快的线路…")
        case .using(let source, let line, let quality):
            if let quality { return FL("正在用：\(verbatim: source) · \(verbatim: line) · \(verbatim: quality)") }
            return FL("正在用：\(verbatim: source) · \(verbatim: line)")
        case .unavailable: return FL("这部片现在没有能播放的线路")
        case .none: return nil
        }
    }

    // MARK: Notice for a remembered item whose source is gone

    /// Shown when the layer was opened from a remembered item and the source it came from has no offer in the title any more (it was
    /// deleted or switched off), or its detail request failed.
    static func originNotice(_ data: VodDetailData) -> String? {
        guard let origin = data.origin else { return nil }
        let present = data.title.offers.contains { $0.source.id == origin.sourceID }
        let failed = data.detailFailures.contains { $0.source.id == origin.sourceID }
        guard !present || failed else { return nil }
        return FL("原来的源“\(verbatim: origin.sourceName)”现在用不了。可以换一个源，或重新搜索这部片。")
    }

    // MARK: Line rows

    static func failureReason(_ failure: VodProbeFailure?) -> String {
        switch failure {
        case .timeout?: return FL("超时")
        case .notVideo?: return FL("地址不是视频")
        case .unreachable?: return FL("连不上")
        case nil: return FL("打不开")
        }
    }

    static func fluencyText(_ rating: VodFluencyRating) -> String {
        switch rating {
        case .smooth: return FL("流畅")
        case .mayBuffer: return FL("可能偶尔缓冲")
        case .willStall: return FL("会卡")
        }
    }

    static func episodesText(count: Int, complete: Bool) -> String {
        if complete { return FL("\(count) 集") }
        return count == 1 ? FL("只有 1 集") : FL("只有 \(count) 集")
    }

    /// The status of one line: `1080p · 5.8 MB/s · 流畅 · 24 集`, `正在测速…`, `打不开`.
    static func status(for line: VodPlayLine, result: VodLineProbeResult?, total: Int, isProbing: Bool) -> (text: String, state: VodLineRowModel.State, help: String, warnings: [String]) {
        guard let result else {
            if isProbing {
                let text = FL("正在测速…")
                return (text, .probing, text, [])
            }
            // A film has one item on every line: the count says nothing there.
            let complete = line.episodes.count >= total
            let text = total > 1 ? episodesText(count: line.episodes.count, complete: complete) : ""
            return (text, .idle, text, total > 1 && !complete ? [text] : [])
        }
        if result.requiresPlaybackVerification {
            var parts: [String] = []
            if let quality = quality(height: result.resolutionHeight) { parts.append(quality) }
            let pending = FL("待播放验证")
            parts.append(pending)
            let count = result.episodeCount > 0 ? result.episodeCount : line.episodes.count
            let incomplete = total > 1 && count < total
            var warnings: [String] = [pending]
            if total > 1 {
                let counted = episodesText(count: count, complete: !incomplete)
                parts.append(counted)
                if incomplete { warnings.append(counted) }
            }
            let text = parts.joined(separator: " · ")
            return (text, .warning, FL("加密流，需实际播放确认"), warnings)
        }
        guard result.playable else {
            return (FL("打不开"), .failed, failureReason(result.failure), [])
        }
        var warnings: [String] = []
        var parts: [String] = []
        if let quality = quality(height: result.resolutionHeight) { parts.append(quality) }
        if let speed = result.measuredBytesPerSecond, speed.isFinite, speed > 0 { parts.append(FlayerFileFacts.speed(speed)) }
        var slow = false
        if let rating = result.fluency {
            parts.append(fluencyText(rating))
            slow = rating != .smooth
            if slow { warnings.append(fluencyText(rating)) }
        }
        let count = result.episodeCount > 0 ? result.episodeCount : line.episodes.count
        let incomplete = total > 1 && count < total
        if total > 1 {
            let counted = episodesText(count: count, complete: !incomplete)
            parts.append(counted)
            if incomplete { warnings.append(counted) }
        }
        let text = parts.joined(separator: " · ")
        return (text, slow || incomplete ? .warning : .ready, text, warnings)
    }

    /// Warning words use the contrast-safe text color; the rest takes the row's own color.
    static func attributedStatus(_ text: String, warnings: [String]) -> AttributedString {
        var attributed = AttributedString(text)
        for word in warnings where !word.isEmpty {
            var from = attributed.startIndex
            while from < attributed.endIndex, let found = attributed[from...].range(of: word) {
                attributed[found].foregroundColor = FlayerPalette.warningText
                from = found.upperBound
            }
        }
        return attributed
    }

    static func lineFacts(_ row: VodLineRowModel, result: VodLineProbeResult?) -> VodLineFacts {
        guard row.isEnabled, let result else { return VodLineFacts(rest: row.subtitle) }
        var parts = row.subtitle.components(separatedBy: " · "), facts = VodLineFacts()
        if let quality = quality(height: result.resolutionHeight), parts.first == quality { facts.quality = quality; parts.removeFirst() }
        if let speed = result.measuredBytesPerSecond, speed.isFinite, speed > 0, parts.first == FlayerFileFacts.speed(speed) { facts.speed = parts.removeFirst() }
        facts.rest = parts.joined(separator: " · ")
        return facts
    }

    static func autoRow(_ data: VodDetailData) -> VodAutoRowModel {
        var subtitle: String?
        if let chosen = data.chosen, let found = resolve(chosen, in: data.title) {
            subtitle = FL("当前：\(verbatim: found.offer.source.name) · \(verbatim: lineName(found.line))")
        }
        return VodAutoRowModel(subtitle: subtitle, isSelected: data.manual == nil, spokenValue: subtitle ?? "")
    }

    /// The groups of the section, one per offer in the configured order, before collapsing.
    static func lineGroups(_ data: VodDetailData) -> [VodLineGroup] {
        let title = data.title
        let total = title.maxEpisodeCount
        var groups: [VodLineGroup] = []
        for offer in title.offers {
            let lines = playableLines(offer)
            let failure = data.detailFailures.first { $0.source.id == offer.source.id }
            var placeholder: VodLinePlaceholder?
            if lines.isEmpty {
                if let failure, !offer.detailLoaded {
                    placeholder = .failed(reason: failure.error.errorDescription ?? FL("打不开"))
                } else if !offer.detailLoaded, data.isLoadingDetail {
                    placeholder = .loading
                }
            }
            let rows = lines.map { line -> VodLineRowModel in
                let selection = selection(offer, line)
                let result = data.probes[selection]
                let status = status(for: line, result: result, total: total, isProbing: data.isProbing)
                let name = lineName(line)
                return VodLineRowModel(id: "\(offer.id)|\(line.id)", selection: selection, title: name, subtitle: status.text, state: status.state,
                                       warnings: status.warnings, isSelected: data.manual == selection, isEnabled: status.state != .failed, help: status.help,
                                       spokenValue: status.text)
            }
            guard !rows.isEmpty || placeholder != nil else { continue }
            groups.append(VodLineGroup(id: offer.id, sourceName: offer.source.name, rows: rows, placeholder: placeholder, sourceID: offer.source.id))
        }
        return groups
    }

    /// The first `limit` rows of the groups (a placeholder counts as a row); groups that lose all their rows drop out.
    static func collapse(_ groups: [VodLineGroup], limit: Int = collapsedLineLimit, expanded: Bool) -> (groups: [VodLineGroup], hidden: Int) {
        let total = groups.reduce(0) { $0 + $1.rowCount }
        guard !expanded, total > limit else { return (groups, 0) }
        var left = limit
        var kept: [VodLineGroup] = []
        for group in groups where left > 0 {
            var copy = group
            if group.rows.count > left {
                copy.rows = Array(group.rows.prefix(left))
                copy.placeholder = nil
                left = 0
            } else {
                left -= group.rows.count
                if group.placeholder != nil {
                    if left > 0 { left -= 1 } else { copy.placeholder = nil }
                }
            }
            if copy.rowCount > 0 { kept.append(copy) }
        }
        return (kept, total - kept.reduce(0) { $0 + $1.rowCount })
    }

    /// 显示全部 n 条线路.
    static func showAllText(count: Int) -> String { FL("显示全部 \(count) 条线路") }

    static func lineSection(_ data: VodDetailData, expanded: Bool) -> VodLineSection? {
        let groups = lineGroups(data)
        let total = groups.reduce(0) { $0 + $1.rowCount }
        if groups.isEmpty {
            // Nothing to choose among: the notice of a remembered item says so, any other title says it on the card.
            guard data.origin != nil, !data.isLoadingDetail else { return nil }
            return VodLineSection(auto: autoRow(data), groups: [], hiddenCount: 0, totalCount: 0, showsNoOtherSource: true, canCollapse: false)
        }
        let collapsed = collapse(groups, expanded: expanded)
        return VodLineSection(auto: autoRow(data), groups: collapsed.groups, hiddenCount: collapsed.hidden, totalCount: total, showsNoOtherSource: false,
                              canCollapse: expanded && total > collapsedLineLimit)
    }

    // MARK: Episodes

    /// The label of an episode that a source gave as its number (`5`, `05`, `第05集`, `EP5`, the app's own `第 5 集`) is shown as the number.
    static func isNumericLabel(_ label: String, number: Int) -> Bool {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || Int(text) != nil { return true }
        if text == FL("第 \(number) 集") { return true }
        return text.range(of: #"^(第\s*\d+\s*[集话話期]|(?i:ep?\.?\s*\d+))$"#, options: .regularExpression) != nil  // l10n-ignore: label pattern
    }

    /// Episode numbers 1...total with the line they are played from; the labels come from the chosen line, else from the longest line.
    static func labelSource(_ data: VodDetailData) -> VodPlayLine? {
        if let chosen = data.chosen, let found = resolve(chosen, in: data.title) { return found.line }
        return data.title.offers.flatMap { playableLines($0) }.max { $0.episodes.count < $1.episodes.count }
    }

    static func episodes(_ data: VodDetailData, range: ClosedRange<Int>) -> [VodEpisodeModel] {
        guard !range.isEmpty, range.lowerBound >= 1 else { return [] }
        let line = labelSource(data)
        let carried = data.chosen.flatMap { resolve($0, in: data.title)?.line }
        let target = targetEpisode(data)
        let watch = data.watch
        return range.map { number in
            let label = line?.episodes.first { $0.number == number }?.label ?? ""
            let numeric = isNumericLabel(label, number: number)
            let progress = (watch.progressByEpisode[number] ?? 0) > 0 ? watch.progressByEpisode[number] : nil
            let watched = progress == nil && watch.watchedEpisodes.contains(number)
            let enabled = carried?.episodes.contains { $0.number == number } ?? false
            let value: String
            if let progress { value = FL("看到 \(FlayerL10n.percent(progress))") }
            else if watched { value = FL("已看完") }
            else { value = FL("未看") }
            return VodEpisodeModel(
                number: number, text: numeric ? String(number) : label.trimmingCharacters(in: .whitespacesAndNewlines), isNamed: !numeric,
                isWatched: watched, progress: progress, isTarget: target == number, isEnabled: enabled,
                help: enabled ? "" : FL("这条线路没有这一集"), spokenLabel: FL("第 \(number) 集"), spokenValue: value,
                spokenHint: target == number ? FL("上次看到这里") : nil)
        }
    }

    /// The track is independent of the selection outline.
    static func progressInset(isTarget _: Bool) -> CGFloat { FlayerSpace.control }

    static func watchedCount(_ data: VodDetailData) -> Int {
        let total = data.title.maxEpisodeCount
        return data.watch.watchedEpisodes.filter { (1...max(total, 1)).contains($0) }.count
    }

    /// `共 24 集 · 已看 4 集`.
    static func episodeSummary(_ data: VodDetailData) -> String {
        FL("共 \(data.title.maxEpisodeCount) 集 · 已看 \(watchedCount(data)) 集")
    }

    /// The episode section belongs only to series that have at least one playable selection.
    static func showsEpisodes(_ data: VodDetailData) -> Bool { kind(data.title) == .series && !allSelections(data.title).isEmpty }

    static func showsEpisodeSkeleton(_ data: VodDetailData) -> Bool { data.title.needsDetailLoad && data.title.maxEpisodeCount == 0 }
}

// MARK: - Paging of long series

/// Every 50 episodes a page; a series of 60 or fewer has none. The first page shown is the one of the episode the primary button leads to.
enum VodEpisodePaging {
    static let pageSize = 50
    static let pagingThreshold = 60

    static func pageCount(total: Int) -> Int {
        guard total > pagingThreshold else { return total > 0 ? 1 : 0 }
        return (total + pageSize - 1) / pageSize
    }

    static func isPaged(total: Int) -> Bool { total > pagingThreshold }

    /// The episode numbers of a page (0-based page index).
    static func range(page: Int, total: Int) -> ClosedRange<Int> {
        guard total > 0 else { return 1...1 }
        guard isPaged(total: total) else { return 1...total }
        let clamped = min(max(page, 0), pageCount(total: total) - 1)
        let low = clamped * pageSize + 1
        return low...min(low + pageSize - 1, total)
    }

    /// `1–50`, `101–120`.
    static func title(page: Int, total: Int) -> String {
        let range = range(page: page, total: total)
        return "\(range.lowerBound)–\(range.upperBound)"
    }

    /// The page an episode is on (0 for an unpaged series).
    static func page(containing episode: Int, total: Int) -> Int {
        guard isPaged(total: total), episode >= 1 else { return 0 }
        return min((min(episode, total) - 1) / pageSize, pageCount(total: total) - 1)
    }

    /// The page that shows first: the one with the episode the primary button leads to (the last one watched when there is none).
    static func initialPage(target: Int?, total: Int) -> Int { page(containing: target ?? 1, total: total) }
}

// MARK: - The optional selector immediately below the measured card

enum VodDetailTab: Hashable { case lines, panSou }

enum VodDetailTabRules {
    static func items(_ data: VodDetailData) -> [FlayerSegmentItem<VodDetailTab>]? {
        guard data.showsPanSouTab else { return nil }
        return [.init(value: .lines, title: linesTitle(data)), .init(value: .panSou, title: FL("网盘资源"))]
    }

    static func linesTitle(_ data: VodDetailData) -> String {
        VodDetailRules.kind(data.title) == .series ? FL("选集与线路") : FL("线路")
    }

    static func effectiveTab(_ chosen: VodDetailTab, _ data: VodDetailData) -> VodDetailTab {
        data.showsPanSouTab ? chosen : .lines
    }
}

/// The VOD master gates the whole detail layer. The cinema also has an independent local opt-in.
struct VodDetailEntryPoints: Equatable {
    var follow: VodFollowSwitches
    var cinema: Bool
    var health: Bool
    var explanations: Bool
    var cloud: Bool

    init(_ preferences: FlayerPreferences) {
        follow = VodFollowSwitches(preferences)
        cinema = preferences.vodEnabled && preferences.allowsLocal(.cinema)
        health = preferences.allowsVod(.sourceHealth)
        explanations = preferences.allowsVod(.sourceExplanations)
        cloud = preferences.allowsVod(.panSou)
    }
}
