import Foundation
import Testing
@testable import Flayer

/// The rules and the controller of the 检测片头片尾 window (no file is read, no analysis runs).
@Suite("Episode patterns window", .serialized)
@MainActor struct EpisodePatternsPanelTests {
    typealias Rules = EpisodePatternsRules

    // MARK: Builders

    private func technical(height: Int? = 1080, container: String? = "mkv", codec: String? = "hevc", audio: Int? = 2, chapters: Int? = 0) -> TitleDetailTechnicalFacts {
        TitleDetailTechnicalFacts(container: container, videoCodec: codec, resolution: height.map { .init(width: $0 * 16 / 9, height: $0) },
                                  audioTrackCount: audio, chapterCount: chapters)
    }

    private func file(_ id: Int64, season: Int = 1, local: Bool = true, duration: Double = 1450, facts: TitleDetailTechnicalFacts? = nil) -> TitleDetailFile {
        let url = local ? URL(fileURLWithPath: "/fixture/雾港的回声/S\(season)E\(id).mkv") : URL(string: "https://example.invalid/\(id).mkv")!  // l10n-ignore
        return TitleDetailFile(id: id, url: url, title: "雾港的回声 \(id)", season: season, episode: Int(id), duration: duration,  // l10n-ignore
                               technical: facts ?? technical())
    }

    private func title(_ files: [TitleDetailFile]) -> TitleDetailLocal {
        TitleDetailLocal(titleKey: "fixture-series", displayTitle: "雾港的回声", year: 2021, kind: .series, files: files, fileExists: { _ in true })  // l10n-ignore
    }

    private func row(_ id: Int64, edition: TitleDetailTechnicalFacts? = nil, local: Bool = true, chapters: Int? = 0, identity: String? = nil,
                     duration: Double = 1450, audio: Int? = 2) -> Rules.EpisodeRow {
        let facts = edition ?? technical(audio: audio, chapters: chapters)
        return Rules.EpisodeRow(id: id, url: URL(fileURLWithPath: "/fixture/\(id).mkv"), fileName: "\(id).mkv", ordinal: Int(id), number: Int(id),
                                duration: duration, editionKey: Rules.editionKey(facts), editionLabel: Rules.editionLabel(facts), isLocal: local,
                                chapterCount: chapters, audioTrackCount: audio, identity: identity ?? "phys-\(id)")
    }

    // MARK: Groups

    @Test func groupsListOnlySeasonsWithAtLeastThreeUsableEpisodes() {
        let files = (1...4).map { file(Int64($0)) } + [file(5, season: 2), file(6, season: 2)] + (7...9).map { file(Int64($0), season: 3, local: false) }
        let groups = Rules.groups(title(files))
        #expect(groups.map(\.id) == [.numbered(1)])
        #expect(groups.first?.episodeCount == 4)
        FlayerL10n.$override.withValue(.zhHans) { #expect(groups.first?.title == "第 1 季") }
    }

    @Test func filmsAndUnmatchedRelatedGroupsAreNeverListed() {
        let t = title((1...3).map { file(Int64($0)) })
        #expect(Rules.groupTitle(.films, in: t) == nil)
        #expect(Rules.groupTitle(.relatedUnmatched(key: "x"), in: t) == nil)
        #expect(Rules.groupTitle(.unnumbered, in: t) == TitleDetailText.unnumbered)
        #expect(Rules.groupTitle(.specials, in: t) == TitleDetailText.specials)
        #expect(Rules.groupTitle(.related(key: "unknown-key"), in: t) == "unknown-key")
    }

    @Test func aKnownPositiveChapterCountKeepsAFileOutOfTheCount() {
        let files = (1...4).map { file(Int64($0), facts: technical(chapters: $0 == 4 ? 12 : 0)) }
        #expect(Rules.groups(title(files)).first?.episodeCount == 3)
        #expect(Rules.groups(title(files), knownNoChaptersOnly: true).first?.episodeCount == 3)
    }

    @Test func anUnknownChapterCountCountsOnlyWhenNotAskedForKnownNoChapters() {
        // 0, 0, nil, nil: two files are known to have none.
        let files = (1...4).map { file(Int64($0), facts: technical(chapters: $0 <= 2 ? 0 : nil)) }
        #expect(Rules.groups(title(files)).first?.episodeCount == 4)
        #expect(Rules.groups(title(files), knownNoChaptersOnly: true).isEmpty)
        // 0, 0, 0, nil: three known files make the group.
        let three = (1...4).map { file(Int64($0), facts: technical(chapters: $0 <= 3 ? 0 : nil)) }
        #expect(Rules.groups(title(three), knownNoChaptersOnly: true).first?.episodeCount == 3)
        // The parameter defaults to false.
        #expect(Rules.groups(title(files)) == Rules.groups(title(files), knownNoChaptersOnly: false))
    }

    @Test func aGroupOfThreeDifferentEditionsCannotBeAnalysedSoItIsNotListed() {
        let files = [file(1, facts: technical(height: 1080)), file(2, facts: technical(height: 720)), file(3, facts: technical(height: 480))]
        #expect(Rules.groups(title(files)).isEmpty)
    }

    @Test func theSamePathCountsOnce() {
        let url = URL(fileURLWithPath: "/fixture/same.mkv")
        let files = [1, 2, 3].map { id in
            TitleDetailFile(id: Int64(id), url: url, title: "x", season: 1, episode: id, duration: 1450, technical: technical())
        }
        #expect(Rules.groups(title(files)).isEmpty)
    }

    // MARK: Editions and rows

    @Test func theEditionKeyAndLabelFollowHeightContainerAndCodec() {
        #expect(Rules.editionKey(technical()) == Rules.editionKey(technical()))
        #expect(Rules.editionKey(technical(height: 720)) != Rules.editionKey(technical(height: 1080)))
        #expect(Rules.editionKey(technical(container: "mp4")) != Rules.editionKey(technical(container: "mkv")))
        #expect(Rules.editionKey(technical(codec: "h264")) != Rules.editionKey(technical(codec: "hevc")))
        #expect(Rules.editionKey(technical(height: nil, container: nil, codec: nil)) == "unknown")
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.editionLabel(technical()) == "1080p · MKV")
            #expect(Rules.editionLabel(technical(container: nil)) == "1080p")
            #expect(Rules.editionLabel(technical(height: nil)) == "MKV")
            #expect(Rules.editionLabel(technical(height: nil, container: nil)) == nil)
        }
    }

    @Test func rowsCarryTheFileFactsAndTheIdentities() {
        let season = TitleDetailSeason(id: .numbered(1), episodes: [file(1), file(2, local: false)])
        let rows = Rules.rows(season, identities: [1: "dev:1"])
        #expect(rows.map(\.id) == [1, 2] && rows.map(\.ordinal) == [1, 2])
        #expect(rows[0].identity == "dev:1" && rows[1].identity == nil)
        #expect(rows[0].isLocal && !rows[1].isLocal)
        #expect(rows[0].fileName == "S1E1.mkv" && rows[0].number == 1 && rows[0].duration == 1450)
    }

    // MARK: Eligibility

    @Test func aFileWithAKnownChapterCountIsNotChoosableButAnUnknownOrZeroCountIs() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.eligibility(row(1, chapters: 8), selected: []) == "这个文件有章节")
            #expect(Rules.eligibility(row(1, chapters: 1), selected: []) == "这个文件有章节")
            #expect(Rules.eligibility(row(1, chapters: 0), selected: []) == nil)
            #expect(Rules.eligibility(row(1, chapters: nil), selected: []) == nil)
        }
    }

    @Test func theFiveReasonsApplyInTheirOrder() {
        FlayerL10n.$override.withValue(.zhHans) {
            let other = technical(height: 720)
            #expect(Rules.eligibility(row(9, edition: technical(chapters: 5), local: false), selected: [row(1)]) == "不是本机文件")
            #expect(Rules.eligibility(row(9, chapters: 5, identity: "phys-1"), selected: [row(1)]) == "这个文件有章节")
            #expect(Rules.eligibility(row(9, identity: "phys-1"), selected: [row(1)]) == "与第 1 集是同一个文件")
            #expect(Rules.eligibility(row(9, edition: other, identity: "phys-1"), selected: [row(1)]) == "与第 1 集是同一个文件")
            #expect(Rules.eligibility(row(9, edition: other), selected: [row(1)]) == "与已选分集的版本不同")
            let six = (1...6).map { row(Int64($0)) }
            #expect(Rules.eligibility(row(9), selected: six) == "最多选 6 集")
            #expect(Rules.eligibility(row(9, edition: other), selected: six) == "与已选分集的版本不同")
            #expect(Rules.eligibility(row(3), selected: six) == nil)   // a chosen row can always be unchosen
            #expect(Rules.eligibility(row(9), selected: [row(1), row(2)]) == nil)
        }
    }

    @Test func twoUnknownEditionsAreTheSameEdition() {
        let unknown = technical(height: nil, container: nil, codec: nil, chapters: 0)
        #expect(Rules.eligibility(row(2, edition: unknown), selected: [row(1, edition: unknown)]) == nil)
        #expect(Rules.eligibility(row(2, edition: unknown), selected: [row(1)]) != nil)
    }

    @Test func preselectTakesTheFirstFourThatFitTogether() {
        let rows = [row(1), row(2), row(3, edition: technical(height: 720)), row(4), row(5), row(6)]
        #expect(Rules.preselect(rows) == [1, 2, 4, 5])
        #expect(Rules.preselect([row(1), row(2), row(3)]) == [1, 2, 3])
        #expect(Rules.preselect([row(1, chapters: 4), row(2, local: false)]).isEmpty)
        #expect(Rules.preselect((1...6).map { row(Int64($0)) }) == [1, 2, 3, 4])
    }

    @Test func theAudioChoicesAreTheTracksEveryChosenFileHas() {
        #expect(Rules.audioChoices([row(1, audio: 3), row(2, audio: 2), row(3, audio: 4)]) == [0, 1])
        #expect(Rules.audioChoices([row(1, audio: nil), row(2, audio: 3)]) == [0])
        #expect(Rules.audioChoices([row(1, audio: 0)]) == [0])
        #expect(Rules.audioChoices([]) == [0])
    }

    @Test func theKernelsEpisodesShareSeriesEditionAndTrackAndAssertNoChapters() {
        let episodes = Rules.episodes([row(1), row(2), row(3)], titleKey: "fixture-series", audioOrdinal: 1)
        #expect(episodes.map(\.episodeID) == ["1", "2", "3"])
        #expect(Set(episodes.map(\.seriesID)) == ["fixture-series"])
        #expect(Set(episodes.map(\.editionID)).count == 1 && episodes.first?.editionID == row(1).editionKey)
        #expect(Set(episodes.map(\.audioOrdinal)) == [1])
        #expect(episodes.allSatisfy { !$0.hasChapters })
        #expect(episodes.map(\.file) == [row(1), row(2), row(3)].map(\.url))
    }

    @Test func tooShortStartsAtOneHundredFortySeconds() {
        #expect(Rules.hasTooShort([row(1, duration: 139.9)]))
        #expect(!Rules.hasTooShort([row(1, duration: 140), row(2, duration: 1450)]))
        #expect(Rules.hasTooShort([row(1), row(2, duration: 60)]))
    }

    @Test func threeToSixEpisodesCanStart() {
        #expect([0, 1, 2, 7].allSatisfy { !Rules.canStart(selectedCount: $0) })
        #expect([3, 4, 5, 6].allSatisfy { Rules.canStart(selectedCount: $0) })
    }

    // MARK: Results

    private func candidate(_ region: Rules.Region, agreement: Double, ids: [Int64]) -> Rules.CandidateSummary {
        Rules.CandidateSummary(region: region, intervals: Dictionary(uniqueKeysWithValues: ids.map { (String($0), Rules.Span(start: Double($0) * 10, end: Double($0) * 10 + 90)) }),
                               agreement: agreement)
    }

    @Test func resultsKeepTheRowOrderAndRoundTheAgreement() {
        let rows = [row(1), row(2), row(3)]
        let both = Rules.results([candidate(.ending, agreement: 0.884, ids: [3, 1, 2]), candidate(.opening, agreement: 0.925, ids: [2, 1, 3])], rows: rows)
        #expect(both.opening?.agreementPercent == 93 && both.ending?.agreementPercent == 88)
        #expect(both.opening?.entries.map(\.rowID) == [1, 2, 3])
        #expect(both.ending?.entries.first == .init(rowID: 1, start: 10, end: 100))
        let one = Rules.results([candidate(.opening, agreement: 0.9, ids: [1, 2, 3])], rows: rows)
        #expect(one.opening != nil && one.ending == nil && !one.isEmpty)
        #expect(Rules.results([], rows: rows).isEmpty)
        // A candidate that names none of the rows is no candidate.
        #expect(Rules.results([candidate(.opening, agreement: 0.9, ids: [8, 9])], rows: rows).isEmpty)
    }

    @Test func theStatusAndTheAnnouncementNameWhatWasFound() {
        FlayerL10n.$override.withValue(.zhHans) {
            let rows = [row(1), row(2), row(3)]
            let both = Rules.results([candidate(.opening, agreement: 0.9, ids: [1]), candidate(.ending, agreement: 0.9, ids: [1])], rows: rows)
            #expect(both.status == "找到片头和片尾候选。" && both.announcement == "找到片头和片尾候选")
            let opening = Rules.results([candidate(.opening, agreement: 0.9, ids: [1])], rows: rows)
            #expect(opening.status == "只找到片头候选。" && opening.announcement == "只找到片头候选")
            let ending = Rules.results([candidate(.ending, agreement: 0.9, ids: [1])], rows: rows)
            #expect(ending.status == "只找到片尾候选。" && ending.announcement == "只找到片尾候选")
        }
    }

    @Test func timesAreWrittenWithThreeFieldsAndSpoken() {
        #expect(Rules.timecode(92) == "00:01:32")
        #expect(Rules.timecode(3725.9) == "01:02:05")
        #expect(Rules.timecode(-1) == "--:--:--")
        #expect(!Rules.spokenTime(92).isEmpty)
        let zh = FlayerL10n.$override.withValue(.zhHans) { Rules.spokenTime(92) }
        let en = FlayerL10n.$override.withValue(.en) { Rules.spokenTime(92) }
        let de = FlayerL10n.$override.withValue(.de) { Rules.spokenTime(92) }
        #expect(Set([zh, en, de]).count == 3, "cached duration formatter must respect FlayerL10n.locale")
    }

    // MARK: Errors

    @Test func everyKernelErrorHasATitleAndAMessageThatNameNoPathOrCase() {
        let cases: [LocalSignalError] = [.localFileRequired, .sourceChanged, .decoderUnavailable, .unsupportedMedia, .invalidSubtitle,
                                         .insufficientSpeech, .ambiguousAlignment, .confirmNewSRT, .invalidEpisodeGroup]
        for error in cases {
            let copy = Rules.errorCopy(error)
            #expect(!copy.title.isEmpty && !copy.message.isEmpty, "\(error)")
            #expect(!copy.message.contains("/") && !copy.message.contains("localFileRequired") && !copy.message.contains("LocalSignalError"))
        }
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.errorCopy(LocalSignalError.invalidEpisodeGroup).title == "无法比较这几集")
            #expect(Rules.errorCopy(LocalSignalError.invalidEpisodeGroup).message.contains("有章节的视频可以直接按章节跳转，不需要检测。"))
            #expect(Rules.errorCopy(LocalSignalError.unsupportedMedia).message == "无法提取音频。可以换一条音轨再试。")
            #expect(Rules.errorCopy(LocalSignalError.decoderUnavailable).title == "无法分析：没有找到 FFmpeg")
            #expect(Rules.errorCopy(CocoaError(.fileReadUnknown)).title == "无法分析")
        }
    }

    // MARK: Footer

    @Test func theFooterSaysWhatTheSelectionAndThePhaseAre() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.footer(selectedCount: 4, phase: .idle, cancelled: false) == ("已选 4 集（需要 3 至 6 集）", false))
            #expect(Rules.footer(selectedCount: 2, phase: .idle, cancelled: false) == ("已选 2 集（需要 3 至 6 集）", true))
            #expect(Rules.footer(selectedCount: 4, phase: .idle, cancelled: true) == ("已取消分析。", false))
            #expect(Rules.footer(selectedCount: 4, phase: .analyzing(count: 4, long: false), cancelled: false).text == "正在分析 4 集…")
            #expect(Rules.footer(selectedCount: 4, phase: .analyzing(count: 4, long: true), cancelled: false).text == "正在分析 4 集…（可能需要几分钟）")
        }
    }

    // MARK: Controller

    /// A series of six local files, the first four chosen once the table is read.
    private func controller(analyze: ((_ episodes: [LocalEpisodePatterns.Episode]) async throws -> [Rules.CandidateSummary])? = nil) async -> EpisodePatternsController {
        let files = (1...6).map { file(Int64($0)) }
        let c = EpisodePatternsController(session: nil, title: title(files), group: .numbered(1),
                                          readIdentities: { urls in Dictionary(uniqueKeysWithValues: urls.map { ($0, "id:" + $0.lastPathComponent) }) })
        if let analyze { c.analyze = analyze }
        await c.loaded()
        return c
    }

    @Test func theTablePreselectsFourEpisodesOnceTheFileIdentitiesAreRead() async {
        let c = await controller()
        #expect(c.data.groups.map(\.id) == [.numbered(1)] && c.data.group == .numbered(1))
        #expect(c.data.rows.count == 6 && c.data.selected == [1, 2, 3, 4] && c.data.audio == [0, 1])
        #expect(c.data.rows.allSatisfy { $0.identity != nil })
    }

    @Test func startingCallsTheKernelWithTheChosenEpisodesAndShowsTheResult() async {
        var received: [LocalEpisodePatterns.Episode] = []
        let c = await controller(analyze: { episodes in
            received = episodes
            return [Rules.CandidateSummary(region: .opening, intervals: ["1": .init(start: 90, end: 180), "2": .init(start: 92, end: 181), "3": .init(start: 91, end: 180), "4": .init(start: 90, end: 179)], agreement: 0.9)]
        })
        await c.loadedSelection()
        c.start()
        #expect(c.data.isAnalyzing)
        await c.finished()
        #expect(received.map(\.episodeID) == ["1", "2", "3", "4"] && received.allSatisfy { !$0.hasChapters })
        guard case .result(let result) = c.data.phase else { Issue.record("expected a result, got \(c.data.phase)"); return }
        #expect(result.opening != nil && result.ending == nil)
    }

    @Test func aRunWithoutCandidatesIsNoEvidenceAndNamesAShortFile() async {
        let c = await controller(analyze: { _ in [] })
        await c.loadedSelection()
        c.start(); await c.finished()
        #expect(c.data.phase == .noEvidence(tooShort: false))
        c.reselect()
        #expect(c.data.phase == .idle)
        let short = EpisodePatternsController(session: nil, title: title((1...4).map { file(Int64($0), duration: $0 == 2 ? 100 : 1450) }), group: .numbered(1),
                                               readIdentities: { _ in [:] })
        short.analyze = { _ in [] }
        await short.loaded()
        await short.loadedSelection()
        short.start(); await short.finished()
        #expect(short.data.phase == .noEvidence(tooShort: true))
    }

    @Test func cancellingStopsTheRunAndKeepsTheSelection() async {
        let gate = Gate()
        let c = await controller(analyze: { _ in await gate.wait(); throw CancellationError() })
        await c.loadedSelection()
        let chosen = c.data.selected
        c.start()
        await gate.entered()
        c.cancel()
        #expect(!c.data.isAnalyzing && c.data.cancelled && c.data.selected == chosen)
        gate.open(); await c.finished()
        #expect(c.data.phase == .idle && c.data.cancelled)
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.footer(selectedCount: c.data.selected.count, phase: c.data.phase, cancelled: c.data.cancelled).text == "已取消分析。")
        }
    }

    @Test func aKernelErrorShowsTheErrorUntilItIsDismissed() async {
        let c = await controller(analyze: { _ in throw LocalSignalError.invalidEpisodeGroup })
        await c.loadedSelection()
        c.start(); await c.finished()
        #expect(c.data.phase == .failed(Rules.errorCopy(LocalSignalError.invalidEpisodeGroup)))
        c.dismissNotice()
        #expect(c.data.phase == .idle)
    }

    @Test func theLongWordingAppearsOnlyWhileRunning() async {
        let gate = Gate()
        let c = await controller(analyze: { _ in await gate.wait(); return [] })
        await c.loadedSelection()
        c.markLong()
        #expect(c.data.phase == .idle)
        c.start(); await gate.entered()
        c.markLong()
        #expect(c.data.phase == .analyzing(count: 4, long: true))
        gate.open(); await c.finished()
    }

    @Test func choosingIsLimitedAndTheControlsAreFrozenWhileRunning() async {
        let gate = Gate()
        let c = await controller(analyze: { _ in await gate.wait(); return [] })
        await c.loadedSelection()
        c.toggle(5); c.toggle(6)
        #expect(c.data.selected == [1, 2, 3, 4, 5, 6])
        let rows = c.data.rows
        c.toggle(1); #expect(c.data.selected == [2, 3, 4, 5, 6])
        c.toggle(1); #expect(c.data.selected == [1, 2, 3, 4, 5, 6])
        #expect(rows.count == 6)
        c.start(); await gate.entered()
        c.toggle(1)
        #expect(c.data.selected.contains(1))
        gate.open(); await c.finished()
    }

    @Test func aSecondOpeningOfTheSameSeriesOnlySwitchesTheGroup() async {
        let files = (1...4).map { file(Int64($0)) } + (5...8).map { file(Int64($0), season: 2) }
        let t = title(files)
        let c = EpisodePatternsController(session: nil, title: t, group: .numbered(1), readIdentities: { _ in [:] })
        await c.loaded()
        #expect(c.data.group == .numbered(1))
        c.reopen(title: t, group: .numbered(2))
        await c.loaded()
        #expect(c.data.group == .numbered(2) && c.data.notice == nil)
        c.reopen(title: t, group: nil)
        #expect(c.data.group == .numbered(2))
    }

    @Test func anotherSeriesReplacesTheContentExceptWhileRunning() async {
        let gate = Gate()
        let c = await controller(analyze: { _ in await gate.wait(); return [] })
        await c.loadedSelection()
        let other = TitleDetailLocal(titleKey: "other-series", displayTitle: "晴空物语", year: 2009, kind: .series,  // l10n-ignore
                                     files: (1...3).map { file(Int64($0 + 20)) }, fileExists: { _ in true })
        c.start(); await gate.entered()
        c.reopen(title: other, group: nil)
        #expect(c.data.title == "雾港的回声" && c.data.isAnalyzing)  // l10n-ignore
        FlayerL10n.$override.withValue(.zhHans) { #expect(c.data.notice == "正在分析“雾港的回声”。取消后才能换一部剧。") }  // l10n-ignore
        gate.open(); await c.finished()
        c.reopen(title: other, group: nil)
        #expect(c.data.title == "晴空物语" && c.data.notice == nil)  // l10n-ignore
    }

    @Test func aSeriesWithoutUsableGroupsShowsTheEmptyWindow() {
        let c = EpisodePatternsController(session: nil, title: title([file(1), file(2)]), group: nil)
        #expect(c.data.groups.isEmpty && c.data.group == nil && c.data.rows.isEmpty)
    }

    @Test func previewHandsTheEpisodeAndTheStartTimeToTheOpener() async {
        let c = await controller()
        await c.loadedSelection()
        var opened: [(URL, Double)] = []
        c.openEpisode = { opened.append(($0, $1)) }
        c.preview(2, 91.5)
        c.preview(99, 1)
        #expect(opened.count == 1 && opened.first?.0.lastPathComponent == "S1E2.mkv" && opened.first?.1 == 91.5)
    }

    @Test func theFixtureIsPlainValues() {
        let data = EpisodePatternsFixture.data()
        #expect(data.rows.count == 6 && data.selected == [1, 2, 3, 4])
        #expect(Rules.eligibility(data.rows[4], selected: data.selectedRows) != nil)
        #expect(data.rows.allSatisfy { !$0.fileName.contains("/") })
    }
}

/// Lets a test hold a fake analysis and release it.
@MainActor private final class Gate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var entry: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        entry?.resume(); entry = nil
        if isOpen { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func entered() async { if waiting == nil { await withCheckedContinuation { entry = $0 } } }
    func open() { isOpen = true; waiting?.resume(); waiting = nil }
}

private extension EpisodePatternsController {
    /// Waits until the table is read, with its preselection.
    func loadedSelection() async { await loaded() }
}
