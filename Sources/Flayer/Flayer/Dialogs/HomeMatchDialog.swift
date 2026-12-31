import AppKit
import SwiftUI

/// What a season-scoped match dialog (`匹配本季…`, or `匹配海报…` on a split unit's own page) acts on: the unit's folder and files, and
/// the anchor's own entry, which is always in the list (choosing it merges the unit back). 0.7.0 decision 3, UI spec 4.
struct HomeMatchScope: Equatable {
    var folderName: String
    var fileCount: Int
    var season: Int
    /// The anchor's own entry (`作为第 N 季`).
    var anchor: ArtworkSearchCandidate
    /// The dialog is the one of a split unit's own page: its title stays `匹配海报`.
    var isUnitPage = false

    /// The folder name as the scope line shows it: at most 40 characters, the tail given up for an ellipsis.
    static let folderNameLimit = 40

    var shortFolderName: String { Self.truncated(folderName) }

    static func truncated(_ name: String) -> String {
        guard name.count > folderNameLimit else { return name }
        return String(name.prefix(folderNameLimit - 1)) + "…"
    }

    /// `只改「第二季」文件夹里的 13 集，其他季不变。` Nil when the unit has no folder name to say (the line is then left out).
    var line: String? {
        guard !folderName.isEmpty else { return nil }
        return FL("只改“\(verbatim: shortFolderName)”文件夹里的 \(fileCount) 集，其他季不变。")
    }

    var title: String { isUnitPage ? FL("匹配海报") : FL("匹配本季") }
    var badge: String { FL("作为第 \(season) 季") }
}

/// The state behind the match dialog (匹配海报…): an editable title and kind, the candidates the services found for them with
/// their pictures, and what to say when matching is off, nothing was found or a service could not be asked. The model talks to the
/// services only through `Backend`, so a test or a snapshot can stand in for them.
@MainActor
final class HomeMatchModel: ObservableObject {
    enum Phase: Equatable {
        case idle, searching, results, empty, matchingOff, noticeUnanswered, historyOff, noServices, failed

        var matchingNoticeTitle: String? {
            switch self {
            case .matchingOff: TitleDetailText.matchingOff
            case .noticeUnanswered: TitleDetailText.noticeUnanswered
            default: nil
            }
        }
    }

    /// What the dialog needs from the outside.
    struct Backend {
        var search: (String, Int?, MediaKindGuess) async -> ArtworkCandidateSearch
        var poster: (ArtworkSearchCandidate) async -> NSImage?
        var choose: (ArtworkSearchCandidate) async -> Result<Void, HomeActionError>
        var turnOnMatching: () async -> Void
        var awaitsPosterAnswer: () -> Bool = { false }

        @MainActor static func live(home: FlayerHomeService, title: HomeTitle) -> Backend {
            Backend(search: { text, year, kind in await home.searchCandidates(title: text, year: year, kind: kind) },
                    poster: { await home.candidatePoster($0, pixelWidth: FlayerMetrics.posterPixelWidth / 2) },
                    choose: { await home.choose($0, for: title) },
                    turnOnMatching: { await home.turnOnOnlineMatching() }, awaitsPosterAnswer: { home.showsOnlineNotice })
        }
    }

    /// The kinds the picker offers.
    static let kinds: [MediaKindGuess] = [.film, .series, .anime]

    @Published var titleText: String
    @Published var kind: MediaKindGuess
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var candidates: [ArtworkSearchCandidate] = []
    @Published private(set) var images: [String: NSImage] = [:]
    @Published private(set) var failedServices: [ArtworkService] = []
    @Published private(set) var errorText: String?
    @Published private(set) var choosingID: String?

    let year: Int?
    /// Set for a season-scoped dialog.
    let scope: HomeMatchScope?
    /// Pre-populated candidates (e.g. Bangumi related subjects when A3 finds >= 2 matches for a role word) listed first.
    let suggestedCandidates: [ArtworkSearchCandidate]
    private let backend: Backend
    private var searchRun = 0

    init(title: HomeTitle, backend: Backend, suggestedCandidates: [ArtworkSearchCandidate] = []) {
        self.titleText = title.displayTitle
        self.year = title.year
        self.scope = nil
        self.kind = Self.kinds.contains(title.guess) ? title.guess : (title.kind == .series ? .series : .film)
        self.suggestedCandidates = suggestedCandidates
        self.backend = backend
        if !suggestedCandidates.isEmpty {
            self.candidates = suggestedCandidates
            self.phase = .results
        }
    }

    /// A model that already shows a result, for the snapshot (no search runs), or seeded with suggested candidates (A3). With a `scope`
    /// the anchor's own entry is always among the candidates, and a model without a search yet already shows it.
    init(title: String, year: Int?, kind: MediaKindGuess, phase: Phase, candidates: [ArtworkSearchCandidate] = [], images: [String: NSImage] = [:],
         failedServices: [ArtworkService] = [], errorText: String? = nil, suggestedCandidates: [ArtworkSearchCandidate] = [],
         scope: HomeMatchScope? = nil, backend: Backend) {
        self.titleText = title
        self.year = year
        self.scope = scope
        self.kind = kind
        self.suggestedCandidates = suggestedCandidates
        let initialCandidates = candidates.isEmpty ? suggestedCandidates : candidates
        let showsRows = phase == .results || !initialCandidates.isEmpty || scope != nil
        self.phase = (phase == .idle && !initialCandidates.isEmpty) ? .results : phase
        self.candidates = showsRows ? Self.arranged(suggested: [], results: initialCandidates, anchor: scope?.anchor) : initialCandidates
        self.images = images
        self.failedServices = failedServices
        self.errorText = errorText
        self.backend = backend
    }

    /// The rows of the list: the suggested candidates, then what the search found, each entry once; with an anchor, its own entry is
    /// always there (where the search put it, else right after the first row).
    static func arranged(suggested: [ArtworkSearchCandidate], results: [ArtworkSearchCandidate], anchor: ArtworkSearchCandidate?) -> [ArtworkSearchCandidate] {
        var seen = Set<String>()
        var list = (suggested + results).filter { seen.insert($0.id).inserted }
        if let anchor, !seen.contains(anchor.id) { list.insert(anchor, at: min(1, list.count)) }
        return list
    }

    /// Whether `candidate` is the anchor's own entry of a season-scoped dialog.
    func isAnchor(_ candidate: ArtworkSearchCandidate) -> Bool { scope?.anchor.id == candidate.id }

    var showsNoticeWithSuggestions: Bool { phase == .results && backend.awaitsPosterAnswer() }

    var canSearch: Bool { !titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && phase != .searching }

    /// Asks the services about the edited title and kind. A newer search makes an older answer obsolete.
    /// Any `suggestedCandidates` (e.g. A3 Bangumi relations) are listed first, deduplicated by candidate ID.
    func search() async {
        guard canSearch else { return }
        searchRun += 1
        let run = searchRun
        phase = .searching
        errorText = nil
        candidates = Self.arranged(suggested: suggestedCandidates, results: [], anchor: scope?.anchor)
        let answer = await backend.search(titleText, year, kind)
        guard run == searchRun else { return }
        failedServices = answer.failedServices
        switch answer.state {
        case .matchingOff:
            phase = suggestedCandidates.isEmpty ? (backend.awaitsPosterAnswer() ? .noticeUnanswered : .matchingOff) : .results
        case .historyOff:
            phase = .historyOff
        case .noServices:
            phase = suggestedCandidates.isEmpty ? .noServices : .results
        case .searched:
            let merged = Self.arranged(suggested: suggestedCandidates, results: answer.candidates, anchor: scope?.anchor)
            candidates = merged
            // The phase tells what the search found; with a scope the anchor's own entry is a row anyway (the dialog draws it above the
            // notice), so the rows say nothing about it.
            let found = !suggestedCandidates.isEmpty || !answer.candidates.isEmpty
            phase = found ? .results : (answer.failedServices.isEmpty ? .empty : .failed)
        }
    }

    /// The picture of one row, fetched when the row appears.
    func loadPoster(_ candidate: ArtworkSearchCandidate) async {
        guard images[candidate.id] == nil, let image = await backend.poster(candidate), !Task.isCancelled else { return }
        images[candidate.id] = image
    }

    /// The user picked a row: the poster is stored and the title locked to it. True when it worked (the dialog closes).
    func choose(_ candidate: ArtworkSearchCandidate) async -> Bool {
        guard choosingID == nil else { return false }
        choosingID = candidate.id
        errorText = nil
        let result = await backend.choose(candidate)
        choosingID = nil
        switch result {
        case .success: return true
        case .failure(let error):
            errorText = error.message
            return false
        }
    }

    /// 开启在线匹配 in the "matching is off" state: switches it on and searches.
    func turnOnMatching() async {
        await backend.turnOnMatching()
        await search()
    }
}

/// The match dialog: title and kind on top, the candidates as rows with poster, title, year and service, and one of the
/// states for matching off, nothing found, a failed search or no service. The list has a fixed height so the dialog does not jump
/// between states.
struct HomeMatchDialog: View {
    @ObservedObject var model: HomeMatchModel
    var autoSearch = true
    var chooseImage: (() -> Void)? = nil
    var openSettings: (() -> Void)? = nil
    let finish: (Bool) -> Void

    @Environment(\.flayerReduceMotion) private var reduceMotion

    static let width = FlayerMetrics.matchDialogWidth

    /// Inspection of the real sheet boundary in an isolated test; no panel, search or image picker is started.
    @TaskLocal static var inspectPresentation: (@MainActor @Sendable (HomeMatchDialog) -> Void)?

    private static func show(window: NSWindow?, make: (_ finish: @escaping (Bool) -> Void) -> HomeMatchDialog) async {
        if let inspectPresentation { inspectPresentation(make { _ in }); return }
        let _: Bool? = await FlayerDialog.run(window: window, width: width) { finish in make { finish($0) } }
    }

    /// Presents the dialog as a sheet and returns when it closes.
    static func present(home: FlayerHomeService, title: HomeTitle, window: NSWindow?, chooseImage: (() -> Void)? = nil, openSettings: (() -> Void)? = nil) async {
        let model = HomeMatchModel(title: title, backend: .live(home: home, title: title))
        await show(window: window) { finish in
            HomeMatchDialog(model: model, chooseImage: chooseImage, openSettings: openSettings, finish: finish)
        }
    }

    /// Presents the match dialog for a single film row inside a series' `剧场版` group (Decision 13; UI spec; A3).
    static func presentForFilm(
        home: FlayerHomeService,
        initialTitle: String,
        year: Int?,
        suggestedCandidates: [ArtworkSearchCandidate] = [],
        window: NSWindow?,
        openSettings: (() -> Void)? = nil,
        onChoose: @escaping (ArtworkSearchCandidate) async -> Result<Void, HomeActionError>
    ) async {
        let backend = HomeMatchModel.Backend(
            search: { text, y, kind in await home.searchCandidates(title: text, year: y, kind: kind) },
            poster: { await home.candidatePoster($0, pixelWidth: FlayerMetrics.posterPixelWidth / 2) },
            choose: onChoose,
            turnOnMatching: { await home.turnOnOnlineMatching() }, awaitsPosterAnswer: { home.showsOnlineNotice }
        )
        let model = HomeMatchModel(title: initialTitle, year: year, kind: .film, phase: .idle, suggestedCandidates: suggestedCandidates, backend: backend)
        let _: Bool? = await FlayerDialog.run(window: window, width: width) { finish in
            HomeMatchDialog(model: model, autoSearch: suggestedCandidates.isEmpty, openSettings: openSettings) { finish($0) }
        }
    }

    /// Presents the match dialog in TV mode (`.series`) for an unmatched related subfolder group (UI spec §2; A3).
    static func presentForSeries(
        home: FlayerHomeService,
        initialTitle: String,
        year: Int?,
        suggestedCandidates: [ArtworkSearchCandidate] = [],
        window: NSWindow?,
        openSettings: (() -> Void)? = nil,
        onChoose: @escaping (ArtworkSearchCandidate) async -> Result<Void, HomeActionError>
    ) async {
        let backend = HomeMatchModel.Backend(
            search: { text, y, kind in await home.searchCandidates(title: text, year: y, kind: kind) },
            poster: { await home.candidatePoster($0, pixelWidth: FlayerMetrics.posterPixelWidth / 2) },
            choose: onChoose,
            turnOnMatching: { await home.turnOnOnlineMatching() }, awaitsPosterAnswer: { home.showsOnlineNotice }
        )
        let model = HomeMatchModel(title: initialTitle, year: year, kind: .series, phase: .idle, suggestedCandidates: suggestedCandidates, backend: backend)
        let _: Bool? = await FlayerDialog.run(window: window, width: width) { finish in
            HomeMatchDialog(model: model, autoSearch: suggestedCandidates.isEmpty, openSettings: openSettings) { finish($0) }
        }
    }

    /// The scope of the dialog for `context`; nil when the unit has no anchor entry to show.
    static func scope(for context: UnitMatchContext, isUnitPage: Bool) -> HomeMatchScope? {
        guard let anchor = context.anchorCandidate else { return nil }
        return HomeMatchScope(folderName: context.folderName, fileCount: context.fileCount, season: context.season, anchor: anchor, isUnitPage: isUnitPage)
    }

    /// What a picked row means in a season-scoped dialog: the row and whether it is the anchor's own entry (choosing it merges the unit back).
    static func choice(of candidate: ArtworkSearchCandidate, in scope: HomeMatchScope?) -> (candidate: ArtworkSearchCandidate, isAnchor: Bool) {
        (candidate, scope?.anchor.id == candidate.id)
    }

    /// Presents the season-scoped dialog (`匹配本季`, or `匹配海报` on a split unit's own page) for one unit. `onChoose` gets the picked row and
    /// whether it is the anchor's own entry (choosing it merges the unit back).
    static func presentForUnit(
        home: FlayerHomeService,
        context: UnitMatchContext,
        isUnitPage: Bool,
        window: NSWindow?,
        chooseImage: (() -> Void)? = nil,
        openSettings: (() -> Void)? = nil,
        onChoose: @escaping (ArtworkSearchCandidate, Bool) async -> Result<Void, HomeActionError>
    ) async {
        let scope = scope(for: context, isUnitPage: isUnitPage)
        let backend = HomeMatchModel.Backend(
            search: { text, y, kind in await home.searchCandidates(title: text, year: y, kind: kind) },
            poster: { await home.candidatePoster($0, pixelWidth: FlayerMetrics.posterPixelWidth / 2) },
            choose: { picked in
                let choice = Self.choice(of: picked, in: scope)
                return await onChoose(choice.candidate, choice.isAnchor)
            },
            turnOnMatching: { await home.turnOnOnlineMatching() }, awaitsPosterAnswer: { home.showsOnlineNotice }
        )
        let model = HomeMatchModel(title: context.initialQuery, year: nil, kind: .series, phase: .idle, scope: scope, backend: backend)
        await show(window: window) { finish in
            HomeMatchDialog(model: model, chooseImage: isUnitPage ? chooseImage : nil, openSettings: openSettings, finish: finish)
        }
    }

    var body: some View {
        RoomDialogColumn(title: model.scope?.title ?? FL("匹配海报"), message: FL("改好片名和类型后搜索，点一张海报就换上它。")) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                if let line = model.scope?.line { scopeLine(line) }
                searchRows
                Group {
                    if model.phase == .noticeUnanswered || model.showsNoticeWithSuggestions {
                        pendingResults
                    } else {
                        // One height in every state, so that the dialog does not jump between them.
                        results.frame(height: FlayerMetrics.matchListHeight)
                    }
                }
                // The rows begin a little left of the text, for the band of light.
                .padding(.leading, -RoomMetrics.beamLead)
                .flayerLayoutProbe("home.match.plate")
                footnote
            }
        } buttons: {
            FlayerPillButton(title: FL("取消"), style: .secondary, size: .hero, isCancel: true) { finish(false) }
        }
        .task { if autoSearch, model.phase == .idle { await model.search() } }
    }

    // MARK: Pieces

    /// `只改「…」文件夹里的 N 集，其他季不变。` under the subtitle: a folder glyph and the line, up to two lines. The folder name is cut at 40
    /// characters; the whole name is the help text.
    private func scopeLine(_ line: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
            Image(systemName: "folder").font(.flayerGlyph(13)).foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
            Text(line).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .help(model.scope?.folderName ?? "")
        .accessibilityElement(children: .combine)
    }

    /// Field, kind and 搜索 in one row when they fit; otherwise the kind control moves to a second row under the field (P8). The
    /// kind control is the segmented picker at its own width (at least 168 pt), and a pop-up menu on the second row when even
    /// the whole row is too narrow for it (G3).
    private var searchRows: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.md) {
                searchField.frame(minWidth: Self.fieldMinimum)
                fittingKinds.segmented.frame(minWidth: FlayerMetrics.matchKindPickerWidth).fixedSize(horizontal: true, vertical: false)
                searchButton
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack(spacing: FlayerSpace.md) {
                    searchField
                    searchButton
                }
                fittingKinds
            }
        }
    }

    /// The least width the title field keeps beside the kind control and the button.
    static let fieldMinimum: CGFloat = 150

    private var searchField: some View {
        FlayerField(placeholder: FL("片名"), text: $model.titleText, style: .field, symbol: "magnifyingglass", autofocus: true,
                    minHeight: FlayerMetrics.homeSearchHeight + FlayerSpace.xs) { Task { await model.search() } }
    }

    private var searchButton: some View {
        FlayerPillButton(title: FL("搜索"), style: searchStyle, isEnabled: model.canSearch) { Task { await model.search() } }
            .fixedSize(horizontal: true, vertical: false)
    }

    var searchStyle: FlayerPillButton.Style {
        (model.phase == .noticeUnanswered || model.showsNoticeWithSuggestions || model.phase == .matchingOff || model.phase == .historyOff) ? .secondary : .prominent
    }

    var kindItems: [FlayerSegmentItem<MediaKindGuess>] {
        HomeMatchModel.kinds.map { FlayerSegmentItem(value: $0, title: Self.kindName($0)) }
    }

    var fittingKinds: FlayerFittingSegmented<MediaKindGuess> {
        FlayerFittingSegmented(label: FL("类型"), selection: $model.kind, items: kindItems)
    }

    /// The calling surface owns these routes. Dismiss the modeless panel / sheet before presenting another.
    struct Recovery {
        var title: String
        var style: FlayerPillButton.Style
        var run: () -> Void
    }

    var recovery: Recovery? {
        switch model.phase {
        case .failed, .noServices:
            guard let chooseImage else { return nil }
            return Recovery(title: FL("选择图片…"), style: .secondary) { finish(false); chooseImage() }
        case .historyOff:
            guard let openSettings else { return nil }
            return Recovery(title: FL("打开设置…"), style: .prominent) { finish(false); openSettings() }
        default: return nil
        }
    }

    static func kindName(_ kind: MediaKindGuess) -> String {
        switch kind {
        case .film: return FL("电影")
        case .series: return FL("剧集", context: "series")
        case .anime: return FL("动画")
        case .unknown: return ""
        }
    }

    @ViewBuilder private var results: some View {
        switch model.phase {
        case .idle:
            note(symbol: "photo.on.rectangle", title: FL("搜索海报"), detail: FL("点“搜索”来查找。"))
        case .searching:
            VStack(spacing: FlayerSpace.md) {
                ProgressView().controlSize(.small)
                Text(FL("正在搜索…")).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .results:
            FlayerScrollView(.vertical, showsIndicators: true) { rows.padding(.bottom, RoomMetrics.dialogListFade) }.roomListEnd()
        case .empty:
            noticeWithAnchor(symbol: "magnifyingglass", title: FL("没有找到匹配的海报"), detail: FL("换个片名或类型再试试。"))
        case .failed:
            noticeWithAnchor(symbol: "wifi.exclamationmark", title: FL("暂时无法连接海报服务"), detail: chooseImage == nil ? FL("稍后再试。") : FL("稍后再试，或者先选一张本地图片。"),
                             actionTitle: recovery?.title, actionStyle: recovery?.style ?? .secondary, action: recovery?.run)
        case .noServices:
            noticeWithAnchor(symbol: "externaldrive.badge.xmark", title: FL("这个类型暂时没有可用的海报服务"), detail: chooseImage == nil ? nil : FL("可以在访达里选一张本地图片作为海报。"),
                             actionTitle: recovery?.title, actionStyle: recovery?.style ?? .secondary, action: recovery?.run)
        case .historyOff:
            note(symbol: "clock.badge.xmark", title: FL("记录播放历史已关闭"),
                 detail: FL("海报匹配需要记录播放历史。在设置里打开后再来。"),
                 actionTitle: recovery?.title, actionStyle: recovery?.style ?? .prominent, action: recovery?.run)
        case .noticeUnanswered:
            pendingResults
        case .matchingOff:
            noticeWithAnchor(symbol: "icloud.slash", title: model.phase.matchingNoticeTitle ?? TitleDetailText.matchingOff,
                             detail: FL("开启后，Flayer 会把已播放视频、在“NAS 与媒体库”中浏览的文件夹以及在其中打开详情页的视频的标题发给 Bangumi、TVmaze 和 TMDB 来查找海报和剧照，不发送文件路径。"),
                             actionTitle: FL("开启在线匹配")) { Task { await model.turnOnMatching() } }
        }
    }

    /// Keep the disclosure and its action outside the scrollable candidate list. The dialog may grow
    /// to the translated text's actual height; neither the season anchor nor stored results can crop it.
    private var pendingResults: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if model.phase == .noticeUnanswered, let anchor = model.scope?.anchor { row(anchor) }
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                Text(TitleDetailText.noticeUnanswered).flayerFont(.roomLine)
                    .flayerLayoutProbe("home.match.disclosure")
                    .foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                Text(FlayerOnlinePosterNotice.text).flayerFont(.roomBody)
                    .foregroundStyle(FlayerPalette.textSecondary).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                FlayerPillButton(title: FL("知道了"), style: .prominent, size: .compact) { Task { await model.turnOnMatching() } }
            }
            .padding(.leading, RoomMetrics.beamLead)
            if model.showsNoticeWithSuggestions {
                FlayerScrollView(.vertical, showsIndicators: true) { rows }
                .frame(height: min(FlayerMetrics.matchPendingListMaxHeight, CGFloat(model.candidates.count) * FlayerMetrics.matchRowHeight))
                .flayerLayoutProbe("home.match.cachedList")
            }
        }
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.matchListHeight, alignment: .topLeading)
    }

    /// A state without results: the notice alone, or in a season-scoped dialog the anchor's own row above it (the unit can always go
    /// back to its anchor) and the notice, with its button, under the row.
    @ViewBuilder
    private func noticeWithAnchor(symbol: String, title: String, detail: String?, actionTitle: String? = nil,
                                  actionStyle: FlayerPillButton.Style = .prominent, action: (() -> Void)? = nil) -> some View {
        if model.scope != nil, !model.candidates.isEmpty {
            VStack(spacing: 0) {
                rows
                note(symbol: symbol, title: title, detail: detail, actionTitle: actionTitle, actionStyle: actionStyle, action: action)
            }
        } else {
            note(symbol: symbol, title: title, detail: detail, actionTitle: actionTitle, actionStyle: actionStyle, action: action)
        }
    }

    /// Every state without rows is the composed empty block (title, caption, optional capsule) in the place of the list.
    private func note(symbol: String, title: String, detail: String?, actionTitle: String? = nil,
                      actionStyle: FlayerPillButton.Style = .prominent, action: (() -> Void)? = nil) -> some View {
        FlayerEmptyState(symbol: symbol, title: title, message: detail, actionTitle: actionTitle, action: action, actionStyle: actionStyle)
            .padding(.leading, RoomMetrics.beamLead)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// No row is "here": a press puts the poster on at once. The one under the pointer has the light.
    private var rows: some View {
        RoomBeamList(selection: String?.none) {
            ForEach(model.candidates) { candidate in row(candidate).roomBeamRow(candidate.id) }
        }
    }

    private func row(_ candidate: ArtworkSearchCandidate) -> some View {
        let busy = model.choosingID == candidate.id
        return Button {
            Task { if await model.choose(candidate) { finish(true) } }
        } label: {
            HStack(spacing: FlayerSpace.lg) {
                thumbnail(model.images[candidate.id])
                    .flayerLayoutProbe("home.match.poster." + candidate.id)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(candidate.title).flayerFont(.roomLine).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2)
                    Text(detail(candidate)).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                }
                Spacer(minLength: FlayerSpace.md)
                if let scope = model.scope, model.isAnchor(candidate) { FlayerBadge(text: scope.badge).fixedSize() }
                if busy { ProgressView().controlSize(.small) }
            }
            .padding(.leading, RoomMetrics.beamLead)
            .padding(.trailing, FlayerSpace.md)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.matchRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .task(id: candidate.id) { await model.loadPoster(candidate) }
        .accessibilityLabel(candidate.title)
        .accessibilityValue(accessibilityDetail(candidate))
    }

    private func accessibilityDetail(_ candidate: ArtworkSearchCandidate) -> String {
        guard let scope = model.scope, model.isAnchor(candidate) else { return detail(candidate) }
        return [detail(candidate), scope.badge].filter { !$0.isEmpty }.joined(separator: FL("，"))
    }

    private func detail(_ candidate: ArtworkSearchCandidate) -> String {
        [candidate.year.map(String.init), candidate.serviceName].compactMap { $0 }.joined(separator: " · ")
    }

    private func thumbnail(_ image: NSImage?) -> some View {
        let shape = RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
        return Rectangle().fill(FlayerPalette.fillHover)
            .overlay {
                if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)) }
            }
            .frame(width: FlayerMetrics.matchRowPoster, height: FlayerMetrics.matchRowPoster / FlayerMetrics.posterAspect)
            .clipShape(shape)
            .accessibilityHidden(true)
    }

    /// What went wrong, under the list.
    @ViewBuilder private var footnote: some View {
        if let text = model.errorText {
            FlayerFormMessage(text: text)
        } else if !model.failedServices.isEmpty, model.phase == .results {
            let names = model.failedServices.map(\.displayName).joined(separator: FL("、"))
            Text(FL("没能连上：\(names)")).flayerFont(.roomNote).foregroundStyle(FlayerPalette.textTertiary)
        }
    }
}
