import Combine
import SwiftUI

// MARK: - Rules

/// The days 最近播放 is read by.
enum RecentsDay: Int, CaseIterable, Sendable {
    case today, yesterday, thisWeek, earlier

    var title: String {
        switch self {
        case .today: return FL("今天")
        case .yesterday: return FL("昨天")
        case .thisWeek: return FL("这周")
        case .earlier: return FL("更早")
        }
    }

    /// A time in the future (another Mac's clock) counts as today.
    static func of(_ date: Date, now: Date, calendar: Calendar) -> RecentsDay {
        if date >= calendar.startOfDay(for: now) { return .today }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return .yesterday }
        return calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) ? .thisWeek : .earlier
    }
}

/// One film of the page and what is said of it.
struct RecentsRow: Identifiable, Equatable {
    let title: HomeTitle
    /// "剩余 38 分钟", with the episode of a series before it.
    let state: String
    /// This Mac, a disk, a drive.
    let source: String
    var id: String { title.key }

    init(_ title: HomeTitle, source: (URL) -> String = RecentsRow.source(of:)) {
        self.title = title
        state = Self.state(of: title)
        self.source = source(title.resumeItem.url)
    }

    static func state(of title: HomeTitle) -> String {
        if title.isFinished { return FL("已看完") }
        // The year of a film is not a state; it is in the tooltip and in what VoiceOver says.
        guard title.kind == .series || title.isCollection else { return title.remainingText ?? "" }
        return title.metaLine
    }

    static func source(of url: URL) -> String {
        guard url.isFileURL else { return TitleDetailFormat.sourceName(of: url) }
        let parts = url.standardizedFileURL.pathComponents
        return parts.count >= 3 && parts[1] == "Volumes" ? parts[2] : FL("本机")
    }

    /// What stands under the name: the state, else the year, else where the film is. `compact`: the season and the episode in their short form.
    func caption(compact: Bool = false) -> String {
        guard !title.isFinished else { return state }
        if compact, title.kind == .series, let short = shortEpisode { return [short, title.remainingText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ") }
        return [state, title.captionText, source].first { !$0.isEmpty } ?? ""
    }

    private var shortEpisode: String? {
        // Chinese has no short form of its own on the home page, where the captions are shorter: no time is left to say there.
        if FlayerL10n.current == .zhHans || FlayerL10n.current == .zhHant, case .episode(let season?, let episode?) = title.caption, season > 0 { return "S\(season) · E\(episode)" }
        let short = title.compactCaptionText
        return short == title.captionText ? nil : short
    }

    /// What VoiceOver says after the name: the episode or the year, what is left, how much was watched, and where the film is.
    var spokenValue: String {
        let watched = title.isFinished ? state : title.progress > 0 ? FL("已看 \(FlayerL10n.percent(min(title.progress, 1)))") : ""
        return [title.isCollection ? title.metaLine : title.captionText, title.isCollection || title.isFinished ? "" : title.remainingText ?? "", watched, source]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Everything the tile stands for, as one sentence: its tooltip. A long name is cut under the picture.
    var spoken: String {
        let caption = title.captionText
        let facts = state.contains(caption) ? [state] : [caption, state]
        return ([title.displayTitle] + facts + [source]).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The rows by day, in the order they come (newest first); a day without rows is left out.
    static func groups(_ titles: [HomeTitle], now: Date = Date(), calendar: Calendar = .current,
                       source: (URL) -> String = RecentsRow.source(of:)) -> [(day: RecentsDay, rows: [RecentsRow])] {
        let byDay = Dictionary(grouping: titles) { RecentsDay.of($0.lastPlayed, now: now, calendar: calendar) }
        return RecentsDay.allCases.compactMap { day in byDay[day].map { (day, $0.map { RecentsRow($0, source: source) }) } }
    }
}

// MARK: - Page

/// 最近播放: everything played, by day, as a wall of wide pictures. The film of the tile the pointer or the keyboard rests on is on the ground.
struct RecentsPage: View {
    let titles: [HomeTitle]
    let home: FlayerHomeService
    let art: RecentsArt
    /// Which day it is; asked again when the day or the time zone changes.
    var clock: () -> Date = { Date() }
    /// The tile the pointer or the keyboard came to rest on.
    let choose: (HomeTitle) -> Void
    let perform: (HomeTitleAction, HomeTitle) -> Void
    var openDetail: (HomeTitle, _ byClick: Bool) -> Void = { _, _ in }
    /// The tile of the title page that was just left: it takes the keyboard focus once.
    var restoreFocusKey: String?
    /// The films have been put into days (a test counts it).
    var arranged: () -> Void = {}

    @StateObject private var dwell = RoomDwell()
    @StateObject private var arrangement = RecentsArrangement()
    @StateObject private var days = FlayerLocal(0)
    /// The tile that still has to take the focus: only once, however often scrolling builds it again.
    @StateObject private var restoring = FlayerLocal<String?>(nil)
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        let frame = frame ?? RoomLayout.frame(windowSize: CGSize(width: RoomLayout.wideFrom, height: 0), sidebarHidden: true), wall = frame.stillWall(textScale: textScale)
        let shown = arrangement.arranged(.init(titles: titles, day: Calendar.current.startOfDay(for: clock()), timeZone: TimeZone.current.identifier,
                                               language: FlayerL10n.current.rawValue, tileWidth: wall.width, textScale: textScale), now: clock, made: arranged)
        let canAddToSeries = shown.hasSeries && home.preferences.value.persistHistory
        // The heading of a day is larger than the line that stands under other page titles.
        VStack(alignment: .leading, spacing: RoomMetrics.pageTitleGap + RoomMetrics.shelfHeadGap) {
            Text(FL("最近播放")).flayerFont(.roomPage).foregroundStyle(FlayerPalette.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(HomeWallSection.countText(shown: titles.count))
                .flayerLayoutProbe("home.recents.title")
            RecentsWall(days: shown.groups, columns: wall.columns, tileWidth: wall.width, gap: frame.pictureGap, restoring: restoring.value,
                        restored: { [restoring] in restoring.value = nil }, rest: { [dwell] row in dwell.rest(on: row.id) { choose(row.title) } },
                        leave: { [dwell] in dwell.leave($0) }, open: { openDetail($0, false) }, play: { perform(.play, $0) }) { row in
                RecentsTile(row: row, compact: shown.captions.isCompact, captionLines: shown.captions.lines, art: art, home: home, canAddToSeries: canAddToSeries && row.title.kind == .film,
                            perform: perform, openDetail: openDetail)
            }
        }
        .task(id: shown.questions) { [art] in await art.follow(titles) }
        .onDisappear { dwell.cancel() }
        .onChange(of: restoreFocusKey, initial: true) { _, key in
            guard let key else { return }
            restoring.value = key
            // The tile is where the page was left, so it is built at once. If it is not (the film is gone), nothing takes the focus later.
            Task { [restoring] in
                try? await Task.sleep(for: .seconds(1))
                if restoring.value == key { restoring.value = nil }
            }
        }
        // Posted on any thread.
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)).receive(on: RunLoop.main)) { _ in days.value += 1 }
    }
}

/// The days of the page and the form of its captions. Working them out measures every caption, so it is done again only when something they
/// depend on is different, not each time the film on the ground changes.
@MainActor private final class RecentsArrangement: ObservableObject {
    struct Input: Equatable {
        var titles: [HomeTitle]
        var day: Date
        var timeZone: String
        var language: String
        var tileWidth: CGFloat
        var textScale: CGFloat
    }

    struct Shown {
        var groups: [(day: RecentsDay, rows: [RecentsRow])]
        /// One decision for the page.
        var captions: RecentsWall.Captions
        var hasSeries: Bool
        /// What is asked about the stored stills: the same however far a film was played, and in whatever order they come.
        var questions: Set<StoredStillQuery>
    }

    private var last: (input: Input, shown: Shown)?

    func arranged(_ input: Input, now: () -> Date, made: () -> Void) -> Shown {
        if let last, last.input == input { return last.shown }
        let groups = RecentsRow.groups(input.titles, now: now())
        let shown = Shown(groups: groups, captions: RecentsWall.captions(of: groups.flatMap(\.rows), width: input.tileWidth, textScale: input.textScale),
                          hasSeries: input.titles.contains { $0.kind == .series }, questions: Set(input.titles.map(RecentsArt.question)))
        last = (input, shown)
        made()
        return shown
    }
}
