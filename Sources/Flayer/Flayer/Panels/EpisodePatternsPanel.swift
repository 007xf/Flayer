import AppKit
import SwiftUI

extension FlayerMetrics {
    static let utilityEpisodePatternsSize = CGSize(width: 600, height: 640)
    static let utilityEpisodePatternsMinimum = CGSize(width: 500, height: 480)
}

/// The window that compares the openings and endings of a few episodes of one series. It proposes candidates only: nothing is saved
/// as a skip point and nothing is skipped.
enum EpisodePatternsPanel {
    static let windowID = "episode-patterns"

    /// Whether the window may open under `p` (the master switch and its own switch).
    static func isAllowed(_ p: FlayerPreferences) -> Bool { p.allowsLocal(.episodePatterns) }

    /// Opens the window on `title` (the group `group` when it has enough episodes). With the switch off nothing opens. An open
    /// window is brought to the front: the same series only switches the group, another series replaces the content unless an
    /// analysis is running (then a notice says so).
    @MainActor static func present(session: FlayerSession, title: TitleDetailLocal, group: TitleDetailSeason.ID?) {
        present(session: session, title: title, group: group, preferences: FlayerPreferencesStore.shared.value)
    }

    /// The same, under the given preferences (the tests).
    @MainActor static func present(session: FlayerSession, title: TitleDetailLocal, group: TitleDetailSeason.ID?,
                                   preferences: FlayerPreferences) {
        guard isAllowed(preferences) else { return }
        if let window = FlayerUtilityWindows.window(id: windowID), let open = EpisodePatternsRegistry.controller {
            open.reopen(title: title, group: group)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = EpisodePatternsController(session: session, title: title, group: group)
        EpisodePatternsRegistry.controller = controller
        FlayerUtilityWindows.present(id: windowID, title: FL("检测片头片尾"),
                                     size: NSSize(width: FlayerMetrics.utilityEpisodePatternsSize.width, height: FlayerMetrics.utilityEpisodePatternsSize.height),
                                     minSize: NSSize(width: FlayerMetrics.utilityEpisodePatternsMinimum.width, height: FlayerMetrics.utilityEpisodePatternsMinimum.height),
                                     sizingOptions: [], parent: session.window, stage: session.ui.stage, onClose: {
            controller.cancel()
            if EpisodePatternsRegistry.controller === controller { EpisodePatternsRegistry.controller = nil }
        }) {
            EpisodePatternsPanelLive(controller: controller)
        }
    }
}

/// The controller of the open window (there is at most one).
@MainActor enum EpisodePatternsRegistry {
    static weak var controller: EpisodePatternsController?
}

// MARK: - Rules

enum EpisodePatternsRules {
    static let minimumEpisodes = 3
    static let maximumEpisodes = 6
    /// Below this length (in seconds) the kernel does not compare an episode.
    static let tooShortSeconds = 140.0

    /// One group of episodes (a season) the window can compare.
    struct GroupChoice: Equatable, Identifiable {
        let id: TitleDetailSeason.ID
        let title: String
        let episodeCount: Int
    }

    /// One file of a group, as the window needs it.
    struct EpisodeRow: Equatable, Identifiable {
        let id: Int64
        let url: URL
        let fileName: String
        /// The 1-based position in the group (the number shown when the file has no episode number).
        let ordinal: Int
        let number: Int?
        let duration: Double
        /// What makes two files the same edition (height, container and video codec; "unknown" when none is known).
        let editionKey: String
        /// "1080p · MKV"; nil when nothing is known.
        let editionLabel: String?
        let isLocal: Bool
        let chapterCount: Int?
        let audioTrackCount: Int?
        /// The physical file (the volume and file identifier), read by the live layer; nil when it could not be read.
        let identity: String?

        var displayNumber: Int { number ?? ordinal }
        var label: String { number.map { TitleDetailText.episode($0) } ?? TitleDetailText.unnumbered }
    }

    enum Region: Equatable { case opening, ending }

    /// The candidates of one region, converted from the kernel's `Candidate`.
    struct CandidateSummary: Equatable {
        var region: Region
        var intervals: [String: Span]
        var agreement: Double
    }

    struct Span: Equatable {
        var start: Double
        var end: Double
    }

    struct RegionResult: Equatable {
        struct Entry: Equatable { var rowID: Int64; var start: Double; var end: Double }
        var agreementPercent: Int
        var entries: [Entry]
    }

    struct PatternsResult: Equatable {
        var opening: RegionResult?
        var ending: RegionResult?

        var isEmpty: Bool { opening == nil && ending == nil }
        var status: String {
            switch (opening != nil, ending != nil) {
            case (true, true): FL("找到片头和片尾候选。")
            case (true, false): FL("只找到片头候选。")
            case (false, true): FL("只找到片尾候选。")
            case (false, false): FL("没有足够证据判断片头片尾")
            }
        }
        var announcement: String {
            switch (opening != nil, ending != nil) {
            case (true, true): FL("找到片头和片尾候选")
            case (true, false): FL("只找到片头候选")
            case (false, true): FL("只找到片尾候选")
            case (false, false): FL("没有足够证据判断片头片尾")
            }
        }
    }

    enum Phase: Equatable {
        case idle
        case analyzing(count: Int, long: Bool)
        case result(PatternsResult)
        case noEvidence(tooShort: Bool)
        case failed(LocalToolErrorCopy)
    }

    // MARK: Groups and rows

    /// The key that says two files are one edition.
    static func editionKey(_ technical: TitleDetailTechnicalFacts) -> String {
        let height = technical.resolution?.height, container = technical.container?.lowercased(), codec = technical.videoCodec?.lowercased()
        guard height != nil || container != nil || codec != nil else { return "unknown" }
        return "\(height.map(String.init) ?? "")|\(container ?? "")|\(codec ?? "")"
    }

    /// "1080p · MKV"; the height or the container alone when that is all that is known; nil when neither is.
    static func editionLabel(_ technical: TitleDetailTechnicalFacts) -> String? {
        let height = technical.resolution.map { String($0.height) }, container = technical.container?.uppercased()
        switch (height, container) {
        case let (height?, container?): return "\(height)p · \(container)"  // language-neutral: digits, a letter and a file type
        case let (height?, nil): return height + "p"
        case let (nil, container?): return container
        default: return nil
        }
    }

    static func groupTitle(_ id: TitleDetailSeason.ID, in title: TitleDetailLocal) -> String? {
        switch id {
        case .numbered(let n): return TitleDetailText.season(n)
        case .specials: return TitleDetailText.specials
        case .unnumbered: return TitleDetailText.unnumbered
        case .related(let key): return title.relatedSeries.first { $0.key == key }?.compositeTitle ?? key
        case .films, .relatedUnmatched: return nil
        }
    }

    /// How many episodes of `season` the window could take at most: the local files that have no known chapters (all of them, or
    /// with `knownNoChaptersOnly` only those known to have none), one per physical file as far as the path tells, and of those the
    /// largest set of one edition (the window compares one edition at a time, so a group that has fewer than three of any edition
    /// cannot be analysed).
    static func qualifyingCount(_ season: TitleDetailSeason, knownNoChaptersOnly: Bool) -> Int {
        var seen = Set<String>(), byEdition: [String: Int] = [:]
        for file in season.episodes where file.url.isFileURL {
            if knownNoChaptersOnly {
                guard let chapters = file.technical.chapterCount, chapters == 0 else { continue }
            } else if let chapters = file.technical.chapterCount, chapters > 0 {
                continue
            }
            guard seen.insert(file.url.standardizedFileURL.path).inserted else { continue }
            byEdition[editionKey(file.technical), default: 0] += 1
        }
        return byEdition.values.max() ?? 0
    }

    /// The groups with at least three episodes the window can use. With `knownNoChaptersOnly` only the local files known to have no
    /// chapters count (an unknown chapter count does not).
    static func groups(_ title: TitleDetailLocal, knownNoChaptersOnly: Bool = false) -> [GroupChoice] {
        title.seasons.compactMap { season in
            guard let name = groupTitle(season.id, in: title) else { return nil }
            let count = qualifyingCount(season, knownNoChaptersOnly: knownNoChaptersOnly)
            return count >= minimumEpisodes ? GroupChoice(id: season.id, title: name, episodeCount: count) : nil
        }
    }

    /// The rows of one group, in the group's order. `identities` maps a file id to its physical file identifier.
    static func rows(_ group: TitleDetailSeason, identities: [Int64: String]) -> [EpisodeRow] {
        group.episodes.enumerated().map { index, file in
            EpisodeRow(id: file.id, url: file.url, fileName: file.url.lastPathComponent, ordinal: index + 1, number: file.episode,
                       duration: file.duration, editionKey: editionKey(file.technical), editionLabel: editionLabel(file.technical),
                       isLocal: file.url.isFileURL, chapterCount: file.technical.chapterCount,
                       audioTrackCount: file.technical.audioTrackCount, identity: identities[file.id])
        }
    }

    // MARK: Choosing episodes

    /// Why `row` cannot be chosen next to `selected` (the first reason that applies); nil when it can.
    static func eligibility(_ row: EpisodeRow, selected: [EpisodeRow]) -> String? {
        if !row.isLocal { return FL("不是本机文件") }
        // The chapter count is known to be positive: 0 and an unknown count (nil) both leave the file choosable.
        if let chapters = row.chapterCount, chapters > 0 { return FL("这个文件有章节") }
        let others = selected.filter { $0.id != row.id }
        if let identity = row.identity, let same = others.first(where: { $0.identity == identity }) {
            return FL("与第 \(same.displayNumber) 集是同一个文件")
        }
        if let first = others.first, first.editionKey != row.editionKey { return FL("与已选分集的版本不同") }
        if !selected.contains(where: { $0.id == row.id }), selected.count >= maximumEpisodes { return FL("最多选 6 集") }
        return nil
    }

    /// The first four episodes that can be chosen together (all of them when there are fewer).
    static func preselect(_ rows: [EpisodeRow]) -> Set<Int64> {
        var chosen: [EpisodeRow] = []
        for row in rows where chosen.count < 4 && eligibility(row, selected: chosen) == nil { chosen.append(row) }
        return Set(chosen.map(\.id))
    }

    /// The audio track numbers (0-based) every chosen file has: at least one, an unknown count counting as one.
    static func audioChoices(_ selected: [EpisodeRow]) -> [Int] {
        let count = max(selected.map { $0.audioTrackCount ?? 1 }.min() ?? 1, 1)
        return Array(0..<count)
    }

    /// The kernel's episodes for the chosen rows; the kernel checks the chapters again.
    static func episodes(_ selected: [EpisodeRow], titleKey: String, audioOrdinal: Int) -> [LocalEpisodePatterns.Episode] {
        let edition = selected.first?.editionKey ?? "unknown"
        return selected.map {
            LocalEpisodePatterns.Episode(episodeID: String($0.id), seriesID: titleKey, editionID: edition, file: $0.url,
                                         audioOrdinal: audioOrdinal, hasChapters: false)
        }
    }

    static func canStart(selectedCount: Int) -> Bool { (minimumEpisodes...maximumEpisodes).contains(selectedCount) }

    static func hasTooShort(_ selected: [EpisodeRow]) -> Bool { selected.contains { $0.duration < tooShortSeconds } }

    // MARK: Results

    /// The candidates in the order of the rows; a region without a candidate stays nil.
    static func results(_ candidates: [CandidateSummary], rows: [EpisodeRow]) -> PatternsResult {
        func region(_ kind: Region) -> RegionResult? {
            guard let candidate = candidates.first(where: { $0.region == kind }) else { return nil }
            let entries = rows.compactMap { row in
                candidate.intervals[String(row.id)].map { RegionResult.Entry(rowID: row.id, start: $0.start, end: $0.end) }
            }
            guard !entries.isEmpty else { return nil }
            return RegionResult(agreementPercent: Int((candidate.agreement * 100).rounded()), entries: entries)
        }
        return PatternsResult(opening: region(.opening), ending: region(.ending))
    }

    static func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--:--" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private final class DurationFormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [FlayerL10n.Language: DateComponentsFormatter] = [:]

        func string(from seconds: Double, language: FlayerL10n.Language, locale: Locale) -> String? {
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateComponentsFormatter
            if let cached = formatters[language] {
                formatter = cached
            } else {
                let made = DateComponentsFormatter()
                made.unitsStyle = .full
                made.allowedUnits = [.hour, .minute, .second]
                var calendar = Calendar(identifier: .gregorian)
                calendar.locale = locale
                made.calendar = calendar
                formatters[language] = made
                formatter = made
            }
            return formatter.string(from: max(0, seconds.rounded(.down)))
        }
    }

    private static let durationFormatters = DurationFormatterCache()

    /// A spoken length ("1 分 32 秒"), through the system's formatter in the app's language.
    static func spokenTime(_ seconds: Double) -> String {
        durationFormatters.string(from: seconds, language: FlayerL10n.current, locale: FlayerL10n.locale) ?? timecode(seconds)
    }

    /// "第 1、2、3、4 集" for the summary of an analysed selection.
    static func analysedText(_ selected: [EpisodeRow]) -> String {
        let separator = FlayerL10n.current.usesSourceText || FlayerL10n.current == .zhHant || FlayerL10n.current == .ja ? "、" : ", "  // l10n-ignore: list separator by language
        let numbers = selected.map { String($0.displayNumber) }.joined(separator: separator)
        return FL("已分析：\(FL("第 \(numbers) 集"))")
    }

    // MARK: Errors

    /// The title and sentence of an error that is not a cancellation (a cancellation shows nothing).
    static func errorCopy(_ error: Error) -> LocalToolErrorCopy {
        guard let signal = error as? LocalSignalError else {
            return LocalToolErrorCopy(title: FL("无法分析"), message: error.localizedDescription)
        }
        switch signal {
        case .localFileRequired:
            return LocalToolErrorCopy(title: FL("无法分析这些文件"), message: FL("所选分集都必须是已下载到本机的普通文件。网盘占位文件、网络位置上的文件不能分析。"))
        case .sourceChanged:
            return LocalToolErrorCopy(title: FL("文件在分析时被改动了"), message: FL("有分集在分析过程中发生了变化。请重新开始分析。"))
        case .decoderUnavailable:
            return LocalToolErrorCopy(title: FL("无法分析：没有找到 FFmpeg"), message: FL("检测片头片尾需要 FFmpeg 与 FFprobe，在 Flayer 的内置组件和系统路径里都没有找到。"))
        case .unsupportedMedia:
            return LocalToolErrorCopy(title: FL("无法读取音轨"), message: LocalToolErrorCopy.sentences(FL("无法提取音频。"), FL("可以换一条音轨再试。")))
        case .invalidEpisodeGroup:
            return LocalToolErrorCopy(title: FL("无法比较这几集"),
                                      message: LocalToolErrorCopy.sentences(FL("请选择同一剧集、同一版本的三至六个不同分集，且均无章节。"), FL("有章节的视频可以直接按章节跳转，不需要检测。")))
        case .invalidSubtitle, .insufficientSpeech, .ambiguousAlignment, .confirmNewSRT:
            return LocalToolErrorCopy(title: FL("无法分析"), message: signal.localizedDescription)
        }
    }

    // MARK: Footer

    /// The status line of the run bar and whether it is a warning.
    static func footer(selectedCount: Int, phase: Phase, cancelled: Bool) -> (text: String, warning: Bool) {
        switch phase {
        case .analyzing(let count, let long):
            return (long ? FL("正在分析 \(count) 集…（可能需要几分钟）") : FL("正在分析 \(count) 集…"), false)
        case .result(let result): return (result.status, false)
        case .noEvidence: return (FL("没有足够证据判断片头片尾"), false)
        case .idle, .failed:
            if cancelled, case .idle = phase { return (FL("已取消分析。"), false) }
            return (FL("已选 \(selectedCount) 集（需要 3 至 6 集）"), !canStart(selectedCount: selectedCount))
        }
    }
}

extension LocalToolErrorCopy {
    /// Two sentences as one message: run together in the languages written without spaces, a space between elsewhere.
    static func sentences(_ first: String, _ second: String) -> String {
        let spaceless = FlayerL10n.current.usesSourceText || FlayerL10n.current == .zhHant || FlayerL10n.current == .ja
        return spaceless ? first + second : first + " " + second
    }
}

// MARK: - Data and actions

struct EpisodePatternsData {
    typealias Rules = EpisodePatternsRules
    var title: String
    var groups: [Rules.GroupChoice]
    var group: TitleDetailSeason.ID?
    var audio: [Int] = [0]
    var selectedAudio = 0
    var rows: [Rules.EpisodeRow]
    var selected: Set<Int64>
    var phase: Rules.Phase = .idle
    /// A notice above the form (a series is being analysed; another cannot be opened meanwhile).
    var notice: String?
    /// The last run was cancelled (the status line says so until something else happens).
    var cancelled = false

    var selectedRows: [Rules.EpisodeRow] { rows.filter { selected.contains($0.id) } }
    var isAnalyzing: Bool { if case .analyzing = phase { true } else { false } }
}

struct EpisodePatternsActions {
    var selectGroup: (TitleDetailSeason.ID) -> Void = { _ in }
    var selectAudio: (Int) -> Void = { _ in }
    var toggle: (Int64) -> Void = { _ in }
    var start: () -> Void = {}
    var cancel: () -> Void = {}
    var preview: (Int64, Double) -> Void = { _, _ in }
    var reselect: () -> Void = {}
    var dismissNotice: () -> Void = {}
}

// MARK: - The window's content

struct EpisodePatternsView: View {
    typealias Rules = EpisodePatternsRules
    let data: EpisodePatternsData
    var actions = EpisodePatternsActions()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var sectionTransition: AnyTransition { FlayerMotion.transition(.fade, reduceMotion: reduceMotion) }

    private static var note: String { FL("结果只供查看，暂时不能保存为跳过点。") }

    private var footer: (text: String, warning: Bool) {
        Rules.footer(selectedCount: data.selected.count, phase: data.phase, cancelled: data.cancelled)
    }

    var body: some View {
        UtilityPanelPage(title: FL("检测片头片尾"), inRoom: true, form: { form }, footer: { runBar })
            .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.phase)
            .accessibilityElement(children: .contain)
    }

    // MARK: Footer

    @ViewBuilder private var runBar: some View {
        if data.groups.isEmpty {
            EmptyView()
        } else {
            let text = footer
            switch data.phase {
            case .analyzing:
                LocalToolRunBar(status: text.text, note: Self.note, isBusy: true, cancel: actions.cancel)
            case .result, .noEvidence:
                LocalToolRunBar(status: text.text, note: Self.note, isBusy: false,
                                primary: .init(title: FL("重新分析"), enabled: true, action: actions.reselect))
            case .idle, .failed:
                LocalToolRunBar(status: text.text, statusIsWarning: text.warning, note: Self.note, isBusy: false,
                                primary: .init(title: FL("开始分析"), enabled: Rules.canStart(selectedCount: data.selected.count), action: actions.start))
            }
        }
    }

    // MARK: Form

    @ViewBuilder private var form: some View {
        if data.groups.isEmpty {
            Section {
                FlayerEmptyState(symbol: "waveform.badge.magnifyingglass", title: FL("没有可以分析的分集"),
                                 message: FL("需要同一部剧里至少 3 集已下载到本机、没有章节的视频文件。"), scale: .small)
            }
        } else {
            if let notice = data.notice {
                Section { FlayerInlineNotice(text: notice, actions: [FlayerNoticeAction(title: FL("知道了"), action: actions.dismissNotice)]) }
            }
            if case .failed(let copy) = data.phase {
                // The grouped form still paints a clear list row on macOS. Use UtilityPanelPage's rowless footer.
                Section {} footer: {
                    FlayerInlineNotice(text: copy.message, actions: [FlayerNoticeAction(title: FL("知道了"), action: actions.dismissNotice)],
                                       status: .warning, title: copy.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            seriesSection
            switch data.phase {
            case .result(let result):
                summarySection(showReselect: true).transition(sectionTransition)
                resultSection(FL("片头"), result.opening, missing: FL("片头：没有足够证据。"), isOpening: true).transition(sectionTransition)
                resultSection(FL("片尾"), result.ending, missing: FL("片尾：没有足够证据。"), isOpening: false).transition(sectionTransition)
                Section { SettingsNote(text: FL("声音一致度表示几集之间这段声音有多相似，不代表它一定是片头或片尾。")) }.transition(sectionTransition)
            case .noEvidence(let tooShort):
                summarySection(showReselect: false).transition(sectionTransition)
                Section {} footer: {
                    FlayerEmptyState(symbol: "waveform.badge.magnifyingglass", title: FL("没有足够证据判断片头片尾"),
                                     message: tooShort ? FL("所选分集里有短于 2 分 20 秒的，太短无法比较。请换几集再试。")
                                                        : FL("这几集开头和结尾没有找到足够长、足够一致的重复声音。这不代表它们没有片头片尾。可以换几集再试。"),
                                     actionTitle: FL("重新选择"), action: actions.reselect, scale: .small)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .transition(sectionTransition)
            default:
                selectionSection
            }
            Section(FL("说明")) {
                Text(FL("在本机比较这几集开头和结尾各约 4 分钟的声音，找出几集都出现的段落。重复出现的声音不一定是片头片尾，也可能是前情回顾或插曲；片尾之后的彩蛋不会被当作片尾。声音不会上传。"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var groupBinding: Binding<TitleDetailSeason.ID?> {
        Binding(get: { data.group }, set: { if let id = $0 { actions.selectGroup(id) } })
    }

    private var audioBinding: Binding<Int> { Binding(get: { data.selectedAudio }, set: { actions.selectAudio($0) }) }

    private var seriesSection: some View {
        Section {
            UtilityValueRow(title: FL("剧名")) { Text(verbatim: data.title).lineLimit(1).truncationMode(.tail) }
            if data.groups.count > 1 {
                Picker(FL("分组"), selection: groupBinding) {
                    ForEach(data.groups) { Text(verbatim: $0.title).tag(Optional($0.id)) }
                }
                .pickerStyle(.menu)
                .disabled(data.isAnalyzing)
            } else if let only = data.groups.first {
                UtilityValueRow(FL("分组"), value: only.title)
            }
            if data.audio.count > 1 {
                Picker(FL("音轨"), selection: audioBinding) {
                    ForEach(data.audio, id: \.self) { Text(FL("第 \($0 + 1) 条音轨")).tag($0) }
                }
                .pickerStyle(.menu)
                .disabled(data.isAnalyzing)
            } else {
                UtilityValueRow(FL("音轨"), value: FL("第 \((data.audio.first ?? 0) + 1) 条音轨"))
            }
        } header: {
            let series = FL("剧集", context: "series")
            Text(series).flayerLayoutProbe("player.episodePatterns.heading." + series)
        }
    }

    private var selectionSection: some View {
        Section(FL("选择 3 至 6 集")) {
            ForEach(data.rows) { row in episodeRow(row) }
        }
        .disabled(data.isAnalyzing)
    }

    private func episodeRow(_ row: Rules.EpisodeRow) -> some View {
        let isOn = data.selected.contains(row.id)
        let reason = isOn ? nil : Rules.eligibility(row, selected: data.selectedRows)
        // Native disabled checkboxes already dim their labels; supply the same treatment to
        // the secondary metadata without dimming the filename a second time.
        let metadata = details(row).opacity(data.isAnalyzing || reason != nil ? FlayerDisabledLook.controlOpacity : 1)
        let content = HStack(spacing: FlayerSpace.md) {
            Text(row.label)
            Text(verbatim: row.fileName).lineLimit(1).truncationMode(.middle).help(row.fileName)
            Spacer(minLength: FlayerSpace.sm)
            metadata
        }
        return VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Toggle(isOn: Binding(get: { isOn }, set: { _ in actions.toggle(row.id) })) {
                ViewThatFits(in: .horizontal) {
                    content
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        HStack(spacing: FlayerSpace.md) { Text(row.label); Text(verbatim: row.fileName).lineLimit(1).truncationMode(.middle) }
                        metadata
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(reason != nil)
            .accessibilityLabel(FL("\(row.label)，\(row.fileName)"))
            .accessibilityValue(isOn ? FL("已选") : FL("未选"))
            .accessibilityHint(reason ?? "")
            if let reason {
                Text(reason).flayerFont(.caption).foregroundStyle(FlayerPalette.textTertiary).padding(.leading, FlayerSpace.xl)
            }
        }
    }

    private func details(_ row: Rules.EpisodeRow) -> some View {
        HStack(spacing: FlayerSpace.md) {
            if let label = row.editionLabel { Text(verbatim: label).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary) }
            Text(verbatim: Rules.timecode(row.duration)).flayerFont(.time).foregroundStyle(FlayerPalette.textTertiary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: Results

    private func summarySection(showReselect: Bool) -> some View {
        Section(FL("选择 3 至 6 集")) {
            HStack {
                Text(Rules.analysedText(data.selectedRows)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: FlayerSpace.md)
                if showReselect { SettingsButton(FL("重新选择"), action: actions.reselect) }
            }
        }
    }

    @ViewBuilder private func resultSection(_ title: String, _ region: Rules.RegionResult?, missing: String, isOpening: Bool) -> some View {
        if let region {
            let percent = "\(region.agreementPercent)%"
            Section {
                ForEach(region.entries, id: \.rowID) { entry in
                    if let row = data.rows.first(where: { $0.id == entry.rowID }) {
                        resultRow(row, entry: entry, isOpening: isOpening)
                    }
                }
            } header: {
                HStack {
                    Text(title)
                    Spacer()
                    Text(FL("声音一致度 \(percent)")).foregroundStyle(FlayerPalette.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(isOpening ? FL("片头，声音一致度 \(percent)") : FL("片尾，声音一致度 \(percent)"))
            }
        } else {
            Section { Text(missing).settingsCaption() }
        }
    }

    private func resultRow(_ row: Rules.EpisodeRow, entry: Rules.RegionResult.Entry, isOpening: Bool) -> some View {
        let start = Rules.timecode(entry.start), end = Rules.timecode(entry.end)
        let range = isOpening ? FL("片头 \(start)–\(end)") : FL("片尾 \(start)–\(end)")
        let spoken = isOpening ? FL("片头 \(Rules.spokenTime(entry.start)) 到 \(Rules.spokenTime(entry.end))")
                               : FL("片尾 \(Rules.spokenTime(entry.start)) 到 \(Rules.spokenTime(entry.end))")
        let button = SettingsButton(FL("定位预览")) { actions.preview(entry.rowID, entry.start) }
            .help(FL("在播放器里打开这一集，从这段开始播放。"))
        // The time never truncates: when it and the button do not fit side by side the button moves under it.
        let rangeText = Text(range).monospacedDigit().lineLimit(1).fixedSize(horizontal: true, vertical: false)
        return FlayerSettingsActionRow(title: row.label) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.md) { rangeText.foregroundStyle(FlayerPalette.textSecondary); button }
                VStack(alignment: .trailing, spacing: FlayerSpace.xs) { rangeText.foregroundStyle(FlayerPalette.textSecondary); button }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.label)
        .accessibilityValue(spoken)
        .accessibilityAction(named: FL("定位预览")) { actions.preview(entry.rowID, entry.start) }
    }
}

// MARK: - Fixtures

/// Data for the render surfaces and the tests: no file is read, no analysis runs.
enum EpisodePatternsFixture {
    typealias Rules = EpisodePatternsRules

    private static func row(_ number: Int, ext: String = "mkv", height: Int = 1080, duration: Double, chapters: Int? = 0) -> Rules.EpisodeRow {
        let name = String(format: "雾港的回声 S01E%02d.%@", number, ext)  // l10n-ignore
        let technical = TitleDetailTechnicalFacts(container: ext, videoCodec: "hevc", resolution: .init(width: height * 16 / 9, height: height),
                                                  audioTrackCount: 2, chapterCount: chapters)
        return Rules.EpisodeRow(id: Int64(number), url: URL(fileURLWithPath: "/fixture/雾港的回声/" + name), fileName: name,  // l10n-ignore
                                ordinal: number, number: number, duration: duration, editionKey: Rules.editionKey(technical),
                                editionLabel: Rules.editionLabel(technical), isLocal: true, chapterCount: chapters, audioTrackCount: 2,
                                identity: "fixture-\(number)")
    }

    static let rows: [Rules.EpisodeRow] = [
        row(1, duration: 1450), row(2, duration: 1445), row(3, duration: 1452), row(4, duration: 1448),
        row(5, ext: "mp4", height: 720, duration: 1448), row(6, duration: 1450),
    ]
    static var groups: [Rules.GroupChoice] { [Rules.GroupChoice(id: .numbered(1), title: TitleDetailText.season(1), episodeCount: 6)] }

    static func data(selected: Set<Int64> = [1, 2, 3, 4], phase: Rules.Phase = .idle, notice: String? = nil) -> EpisodePatternsData {
        EpisodePatternsData(title: "雾港的回声", groups: groups, group: .numbered(1), audio: [0, 1], selectedAudio: 0,  // l10n-ignore
                            rows: rows, selected: selected, phase: phase, notice: notice)
    }

    static var noEligibleGroup: EpisodePatternsData {
        EpisodePatternsData(title: "雾港的回声", groups: [], group: nil, rows: [], selected: [])  // l10n-ignore
    }

    private static func region(_ percent: Int, _ spans: [(Double, Double)]) -> Rules.RegionResult {
        Rules.RegionResult(agreementPercent: percent,
                           entries: spans.enumerated().map { .init(rowID: Int64($0.offset + 1), start: $0.element.0, end: $0.element.1) })
    }

    static let openingEnding = Rules.PatternsResult(
        opening: region(92, [(92, 181), (90, 179), (12, 101), (91, 180)]),
        ending: region(88, [(1360, 1438), (1355, 1433), (1362, 1440), (1358, 1436)]))
    static let openingOnly = Rules.PatternsResult(opening: region(92, [(92, 181), (90, 179), (12, 101), (91, 180)]), ending: nil)
}

// MARK: - Live

/// Holds the window's state, the analysis task and the open-the-episode actions. This is the only place that touches the session.
@MainActor
final class EpisodePatternsController: ObservableObject {
    typealias Rules = EpisodePatternsRules
    @Published private(set) var data: EpisodePatternsData
    private(set) var title: TitleDetailLocal
    private weak var session: FlayerSession?
    private var allRows: [Int64: [Rules.EpisodeRow]] = [:]
    private var groupSeasons: [TitleDetailSeason.ID: TitleDetailSeason] = [:]
    private var task: Task<Void, Never>?
    private var longTask: Task<Void, Never>?
    /// Tells the run that is going from one that was stopped: a stopped run changes nothing when it ends.
    private var runID = UUID()
    private var identityTask: Task<Void, Never>?
    /// The analysis of the kernel (a seam for tests): by default `LocalEpisodePatterns.suggest`.
    var analyze: ([LocalEpisodePatterns.Episode]) async throws -> [Rules.CandidateSummary] = { episodes in
        try await LocalEpisodePatterns.suggest(episodes).map {
            Rules.CandidateSummary(region: $0.region == .nearBeginning ? .opening : .ending,
                                   intervals: $0.intervals.mapValues { Rules.Span(start: $0.start, end: $0.end) }, agreement: $0.agreement)
        }
    }
    /// Reads the physical file identifiers (a seam for tests; the default reads the file system off the main actor).
    var readIdentities: ([URL]) async -> [URL: String] = { urls in
        await Task.detached {
            var result: [URL: String] = [:]
            for url in urls where url.isFileURL {
                if let id = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier { result[url] = String(describing: id) }
            }
            return result
        }.value
    }
    /// Opens an episode in the player at a time (a seam for tests).
    var openEpisode: (URL, Double) -> Void = { _, _ in }

    init(session: FlayerSession?, title: TitleDetailLocal, group: TitleDetailSeason.ID?,
         readIdentities: (([URL]) async -> [URL: String])? = nil) {
        self.session = session
        if let readIdentities { self.readIdentities = readIdentities }
        self.title = title
        data = EpisodePatternsData(title: title.displayTitle, groups: [], group: nil, rows: [], selected: [])
        openEpisode = { [weak self] url, start in self?.defaultOpen(url, start) }
        load(title: title, group: group)
    }

    // MARK: Content

    private func load(title: TitleDetailLocal, group: TitleDetailSeason.ID?) {
        self.title = title
        let groups = Rules.groups(title)
        groupSeasons = Dictionary(uniqueKeysWithValues: title.seasons.map { ($0.id, $0) })
        let chosen = group.flatMap { id in groups.first { $0.id == id }?.id } ?? groups.first?.id
        data = EpisodePatternsData(title: title.displayTitle, groups: groups, group: chosen, rows: [], selected: [])
        if let chosen { showGroup(chosen) }
    }

    /// Shows a group's episodes; the table appears once the physical file identifiers are read.
    private func showGroup(_ id: TitleDetailSeason.ID) {
        guard let season = groupSeasons[id] else { return }
        data.group = id
        data.phase = .idle; data.cancelled = false
        identityTask?.cancel()
        let urls = season.episodes.map(\.url)
        identityTask = Task { @MainActor in
            let found = await readIdentities(urls)
            guard !Task.isCancelled, data.group == id else { return }
            var identities: [Int64: String] = [:]
            for file in season.episodes { if let identity = found[file.url] { identities[file.id] = identity } }
            let rows = Rules.rows(season, identities: identities)
            data.rows = rows
            data.selected = Rules.preselect(rows)
            refreshAudio()
        }
    }

    private func refreshAudio() {
        data.audio = Rules.audioChoices(data.selectedRows)
        if !data.audio.contains(data.selectedAudio) { data.selectedAudio = data.audio.first ?? 0 }
    }

    /// Waits until the table of the shown group is built (the tests; the window shows it as soon as it is).
    func loaded() async { await identityTask?.value }

    /// Waits for the analysis that is going (the tests).
    func finished() async { await task?.value }

    /// The window was opened again, on `title` and `group`.
    func reopen(title newTitle: TitleDetailLocal, group: TitleDetailSeason.ID?) {
        if newTitle.titleKey == title.titleKey {
            if let group, !data.isAnalyzing, data.groups.contains(where: { $0.id == group }), group != data.group { showGroup(group) }
        } else if data.isAnalyzing {
            data.notice = FL("正在分析“\(data.title)”。取消后才能换一部剧。")
        } else {
            load(title: newTitle, group: group)
        }
    }

    // MARK: Actions

    func selectGroup(_ id: TitleDetailSeason.ID) { guard !data.isAnalyzing, id != data.group else { return }; showGroup(id) }

    func selectAudio(_ ordinal: Int) { guard !data.isAnalyzing, data.audio.contains(ordinal) else { return }; data.selectedAudio = ordinal }

    func toggle(_ id: Int64) {
        guard !data.isAnalyzing, let row = data.rows.first(where: { $0.id == id }) else { return }
        if data.selected.contains(id) {
            data.selected.remove(id)
        } else if Rules.eligibility(row, selected: data.selectedRows) == nil {
            data.selected.insert(id)
        }
        data.cancelled = false
        refreshAudio()
    }

    func start() {
        guard !data.isAnalyzing, Rules.canStart(selectedCount: data.selected.count) else { return }
        let rows = data.selectedRows
        let episodes = Rules.episodes(rows, titleKey: title.titleKey, audioOrdinal: data.selectedAudio)
        data.phase = .analyzing(count: rows.count, long: false); data.cancelled = false; data.notice = nil
        let id = UUID()
        runID = id
        longTask?.cancel()
        longTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, runID == id else { return }
            markLong()
        }
        task = Task { @MainActor in
            do {
                let candidates = try await analyze(episodes)
                guard runID == id else { return }
                finish(.result(Rules.results(candidates, rows: rows)), rows: rows)
            } catch {
                guard runID == id else { return }
                if error is CancellationError {
                    data.phase = .idle; data.cancelled = true
                } else {
                    data.phase = .failed(Rules.errorCopy(error))
                }
            }
            if runID == id { longTask?.cancel(); task = nil }
        }
    }

    /// Sets the long-running wording (after 30 seconds of analysis).
    func markLong() {
        if case .analyzing(let count, _) = data.phase { data.phase = .analyzing(count: count, long: true) }
    }

    private func finish(_ phase: Rules.Phase, rows: [Rules.EpisodeRow]) {
        var resolved = phase
        if case .result(let result) = phase, result.isEmpty { resolved = .noEvidence(tooShort: Rules.hasTooShort(rows)) }
        data.phase = resolved
        if case .result(let result) = resolved { AccessibilityNotification.Announcement(result.announcement).post() }
        if case .noEvidence = resolved { AccessibilityNotification.Announcement(FL("没有足够证据判断片头片尾")).post() }
        FlayerUtilityWindows.growToFit(id: EpisodePatternsPanel.windowID) { EpisodePatternsPanelLive(controller: self) }
    }

    /// Stops an analysis that is going (the button, Esc or the window closing); a run that ends later changes nothing.
    func cancel() {
        identityTask?.cancel()
        guard data.isAnalyzing else { return }
        runID = UUID()
        task?.cancel(); longTask?.cancel(); longTask = nil
        data.phase = .idle; data.cancelled = true
    }

    func reselect() {
        guard !data.isAnalyzing else { return }
        data.phase = .idle; data.cancelled = false
    }

    func dismissNotice() {
        data.notice = nil
        if case .failed = data.phase { data.phase = .idle }
    }

    func preview(_ id: Int64, _ start: Double) {
        guard let row = data.rows.first(where: { $0.id == id }) else { return }
        openEpisode(row.url, start)
    }

    private func defaultOpen(_ url: URL, _ start: Double) {
        guard let session else { return }
        if LocalMediaTarget.current(session)?.url.standardizedFileURL == url.standardizedFileURL {
            session.controller.seek(.absolute(start))
            session.controller.play()
        } else {
            _ = session.open(FlayerOpenRequest(source: .url(url), autoplay: true, startTime: start))
        }
    }

    var actions: EpisodePatternsActions {
        EpisodePatternsActions(selectGroup: { [weak self] in self?.selectGroup($0) }, selectAudio: { [weak self] in self?.selectAudio($0) },
                               toggle: { [weak self] in self?.toggle($0) }, start: { [weak self] in self?.start() },
                               cancel: { [weak self] in self?.cancel() }, preview: { [weak self] in self?.preview($0, $1) },
                               reselect: { [weak self] in self?.reselect() }, dismissNotice: { [weak self] in self?.dismissNotice() })
    }
}

/// The window's content: the view on the controller's state.
struct EpisodePatternsPanelLive: View {
    @ObservedObject var controller: EpisodePatternsController

    var body: some View {
        EpisodePatternsView(data: controller.data, actions: controller.actions)
            .onDisappear { controller.cancel() }
    }
}
