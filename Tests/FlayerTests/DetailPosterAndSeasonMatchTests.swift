import AppKit
import Foundation
import Testing
@testable import Flayer

private let anchorKey = "晴空物语|2009"
private let unitKey = "晴空物语|2009#s2"
private let seasonTwo = SeriesUnitScope(anchorKey: anchorKey, season: 2)!

private actor ChosenLog {
    private(set) var entries: [(id: String, isAnchor: Bool)] = []
    func note(_ id: String, isAnchor: Bool) { entries.append((id, isAnchor)) }
}

/// 0.7.0 UI1: the detail poster (what it plays, its menu), the season-scoped match dialog, the navigation after a merge-back, the tile
/// menu's restore item for a hand match, the five new strings and the compact page menu on the drive page.
@MainActor
@Suite("Detail poster and season-scoped match", .serialized)
struct DetailPosterAndSeasonMatchTests {
    typealias Menu = TitleDetailPosterMenu

    private func actions(_ facts: Menu.Facts) -> [[Menu.Action]] { Menu.groups(facts).map { $0.map(\.action) } }

    // MARK: The poster menu, per page kind

    @Test func menuListsExactlyTheTableRowsForEveryPageKind() {
        let resume = "继续播放"
        // Series: own season (and specials, unnumbered, a matched related series that is no split unit).
        #expect(actions(.init(page: .series(.plain), primaryTitle: resume, offersFromStart: true))
                == [[.play, .playFromStart], [.matchPoster, .chooseImage]])
        #expect(actions(.init(page: .series(.plain), primaryTitle: "播放", tileLocked: true))
                == [[.play], [.matchPoster, .chooseImage, .restoreAutomatic]])
        // A folder season N >= 2 of a key with two or more units: 匹配本季…, and 恢复本季自动识别 only while the unit is locked.
        #expect(actions(.init(page: .series(.folderSeason), primaryTitle: resume, offersFromStart: true))
                == [[.play, .playFromStart], [.matchPoster, .matchSeason, .chooseImage]])
        #expect(actions(.init(page: .series(.folderSeason), primaryTitle: resume, unitLocked: true))
                == [[.play], [.matchPoster, .matchSeason, .chooseImage, .restoreSeason]])
        // A split unit selected: both locks can exist together.
        #expect(actions(.init(page: .series(.splitUnit), primaryTitle: "播放", tileLocked: true, unitLocked: true))
                == [[.play], [.matchPoster, .matchSeason, .chooseImage, .restoreAutomatic, .restoreSeason]])
        #expect(actions(.init(page: .series(.splitUnit), primaryTitle: "播放"))
                == [[.play], [.matchPoster, .matchSeason, .chooseImage]])
        // An unmatched related group, a 剧场版 film.
        #expect(actions(.init(page: .series(.unmatchedRelated), primaryTitle: "播放"))
                == [[.play], [.matchPoster, .matchRelated, .chooseImage]])
        #expect(actions(.init(page: .series(.memberFilm), primaryTitle: resume, offersFromStart: true))
                == [[.play, .playFromStart], [.matchPoster, .matchFilm, .chooseImage]])
        // A split unit's own page: no 匹配本季… (the unit-scoped 匹配海报… is its match), the tile-wide restore.
        #expect(actions(.init(page: .splitUnitPage, primaryTitle: resume, offersFromStart: true, tileLocked: true))
                == [[.play, .playFromStart], [.matchPoster, .chooseImage, .restoreAutomatic]])
        // Film: group 3 only when the film can join a series.
        #expect(actions(.init(page: .film, primaryTitle: "播放", canAddToSeries: true))
                == [[.play], [.matchPoster, .chooseImage], [.addToSeries]])
        #expect(actions(.init(page: .film, primaryTitle: "播放"))
                == [[.play], [.matchPoster, .chooseImage]])
        #expect(actions(.init(page: .bareFile, primaryTitle: "播放", canAddToSeries: true))
                == [[.play], [.matchPoster, .chooseImage]], "only a film can join a series")
        // Web video and drive detail: the play group alone.
        #expect(actions(.init(page: .webVideo, primaryTitle: "播放")) == [[.play]])
        #expect(actions(.init(page: .drive, primaryTitle: resume, offersFromStart: true, tileLocked: true, unitLocked: true))
                == [[.play, .playFromStart]])
    }

    @Test func matchThisSeasonOnlyOnFolderSeasonsAndSplitUnits() {
        let kinds: [(Menu.Page, Bool)] = [
            (.series(.plain), false), (.series(.folderSeason), true), (.series(.splitUnit), true), (.series(.unmatchedRelated), false),
            (.series(.memberFilm), false), (.splitUnitPage, false), (.film, false), (.bareFile, false), (.webVideo, false), (.drive, false),
        ]
        for (page, expected) in kinds {
            let list = actions(.init(page: page, primaryTitle: "播放", tileLocked: true, unitLocked: true, canAddToSeries: true)).flatMap { $0 }
            #expect(list.contains(.matchSeason) == expected, "\(page)")
            #expect(list.contains(.restoreSeason) == expected, "\(page): the unit restore goes with the unit match")
        }
    }

    @Test func historyOffDisablesTheArtworkItemsAndNotThePlayOnes() {
        let facts = Menu.Facts(page: .film, primaryTitle: "播放", tileLocked: true, historyOn: false, canAddToSeries: true)
        let groups = Menu.groups(facts)
        #expect(groups[0].allSatisfy { $0.isEnabled })
        #expect(groups[1].allSatisfy { !$0.isEnabled } && groups[2].allSatisfy { !$0.isEnabled })
        // A missing file switches the play group off, as it does the header's buttons.
        let missing = Menu.groups(.init(page: .series(.plain), primaryTitle: "继续播放", primaryEnabled: false, offersFromStart: true))
        #expect(missing[0].allSatisfy { !$0.isEnabled } && missing[1].allSatisfy { $0.isEnabled })
    }

    @Test func menuTitlesAreTheExistingAndTheNewStrings() {
        #expect(Menu.title(of: .matchSeason, primaryTitle: "") == FL("匹配本季…"))
        #expect(Menu.title(of: .restoreSeason, primaryTitle: "") == FL("恢复本季自动识别"))
        #expect(Menu.title(of: .matchPoster, primaryTitle: "") == FL("匹配海报…"))
        #expect(Menu.title(of: .restoreAutomatic, primaryTitle: "") == FL("恢复自动海报"))
        #expect(Menu.title(of: .addToSeries, primaryTitle: "") == FL("加入剧集…"))
        #expect(Menu.title(of: .play, primaryTitle: "继续播放") == "继续播放")
        #expect(Menu.title(of: .playFromStart, primaryTitle: "") == TitleDetailText.playFromStart)
    }

    // MARK: The pages of the units, as the model sees them

    @Test func pageKindAndFactsFollowTheSelectedUnit() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        try r.seedF1()
        let model = try await r.page(anchorKey)
        func facts(tileLocked: Bool = false) -> Menu.Facts {
            Menu.facts(model: model, presentation: nil, primary: TitleDetailCard.primary(local: model.local, missing: model.missing),
                       tileLocked: tileLocked, canAddToSeries: false)
        }
        model.select(season: .numbered(1))
        #expect(Menu.page(model: model) == .series(.plain))
        model.select(season: .numbered(2))
        #expect(Menu.page(model: model) == .series(.folderSeason))
        #expect(facts().unitLocked == false && actions(facts()).flatMap { $0 }.contains(.matchSeason))

        // A hand match splits the unit off: the related segment, locked.
        let matched = await model.matchSelectedUnit(r.candidate("9002", "晴空物语2", year: 2013))
        #expect(matched == .success(.split(unitKey: unitKey)))
        #expect(Menu.page(model: model) == .series(.splitUnit))
        let split = facts(tileLocked: true)
        #expect(split.unitLocked && split.historyOn)
        #expect(actions(split).flatMap { $0 }.contains(.restoreSeason))

        // The unit's own page.
        let unitPage = try await r.page(unitKey)
        #expect(Menu.page(model: unitPage) == .splitUnitPage)
        let own = Menu.facts(model: unitPage, presentation: nil, primary: TitleDetailCard.primary(local: unitPage.local, missing: []),
                             tileLocked: false, canAddToSeries: false)
        #expect(own.tileLocked, "a locked unit page offers the tile-wide restore")
        let list = actions(own).flatMap { $0 }
        #expect(list.contains(.matchPoster) && list.contains(.restoreAutomatic) && !list.contains(.matchSeason))

        // Restore: the unit goes back, the menu loses its unit restore.
        let restored = await model.restoreSelectedUnit()
        #expect(restored == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        #expect(Menu.page(model: model) == .series(.folderSeason) && facts().unitLocked == false)
        #expect(!actions(facts()).flatMap { $0 }.contains(.restoreSeason))
    }

    @Test func historyOffPageDisablesTheArtworkItems() async throws {
        let r = try await UnitSurfaceRig.make(online: true, history: false)
        defer { r.finish() }
        try r.seedF1()
        let model = try await r.page(anchorKey)
        model.select(season: .numbered(2))
        let facts = Menu.facts(model: model, presentation: nil, primary: TitleDetailCard.primary(local: model.local, missing: []),
                               tileLocked: false, canAddToSeries: false)
        #expect(!facts.historyOn)
        #expect(Menu.groups(facts)[1].allSatisfy { !$0.isEnabled })
    }

    // MARK: The poster plays what the header's button plays

    private func file(_ id: Int64, _ name: String, resume: Double = 0, watched: Bool = false) -> TitleDetailFile {
        TitleDetailFile(id: id, url: URL(fileURLWithPath: "/fixture/Sky Tale/\(name).mkv"), title: name, season: 1, episode: Int(id),
                        duration: 1440, resumePosition: resume, watched: watched, lastPlayed: resume > 0 ? Date(timeIntervalSince1970: 1_800_000_000) : nil)
    }

    private func same(_ lhs: FlayerOpenRequest?, _ rhs: FlayerOpenRequest?) -> Bool { String(describing: lhs) == String(describing: rhs) }

    private func local(_ files: [TitleDetailFile], preferred: Int64? = nil, kind: TitleDetailKind = .series, isDrive: Bool = false) -> TitleDetailLocal {
        TitleDetailLocal(titleKey: anchorKey, displayTitle: "晴空物语", year: 2009, kind: kind, files: files, preferredFileID: preferred, isDrive: isDrive,
                         fileExists: { _ in true })
    }

    /// The header card of a related unit or a 剧场版 film: its own requests, labels and target file.
    private func presentation(file: TitleDetailFile, label: String, primary: TitleDetailCard.Primary) -> TitleDetailCard.GroupPresentation {
        .init(transitionKey: label, eyebrow: "", titlePrimary: label, titleSecondary: nil, metaLine: "", overviewArea: .none, fallbackChip: nil,
              posterTMDB: nil, usesFilmPlaceholderWhenNoPoster: false, resume: nil, primary: primary,
              primaryAccessibilityLabel: "继续播放，" + label, fromStartAccessibilityLabel: "从头播放，" + label,
              continueRequest: file.continueRequest, playFromStartRequest: file.playFromStartRequest, targetFile: file,
              accessibilityLabel: label, isUnmatchedFilm: false)
    }

    @Test func posterTargetFollowsTheHeaderOnEveryPageKind() {
        let own = [file(1, "Sky Tale 01", watched: true), file(2, "Sky Tale 02", resume: 600), file(3, "Sky Tale 03")]
        let other = file(40, "Sky Tale 2 Film", resume: 300)
        // Plain page: the page's own playback file; resumable, so ⌘Return plays from the start.
        let plain = local(own, preferred: 2)
        let plainPrimary = TitleDetailCard.primary(local: plain, missing: [])
        let plainTarget = TitleDetailCard.resumeTarget(local: plain, presentation: nil, primary: plainPrimary, isDrive: false, selectedGroup: nil, selectedFilm: nil)
        #expect(same(plainTarget.request(.resume), own[1].continueRequest) && same(plainTarget.request(.fromStart), own[1].playFromStartRequest))
        #expect(plainTarget.targetFile?.id == 2 && !plainTarget.usesGroupTarget)
        #expect(plainTarget.primaryLabel == plainPrimary.title && plainTarget.fromStartLabel == TitleDetailText.playFromStart)
        #expect(plainTarget.commandReturn == .fromStart && same(plainTarget.commandReturnRequest, own[1].playFromStartRequest))

        // A related unit's group and a 剧场版 film: the group's own request, target file and spoken labels, not the page's.
        for label in ["晴空物语2", "剧场版 星环"] {
            let group = presentation(file: other, label: label, primary: plainPrimary)
            let target = TitleDetailCard.resumeTarget(local: plain, presentation: group, primary: plainPrimary, isDrive: false,
                                                      selectedGroup: nil, selectedFilm: nil)
            #expect(same(target.request(.resume), other.continueRequest) && !same(target.request(.resume), own[1].continueRequest), Comment(rawValue: label))
            #expect(same(target.request(.fromStart), other.playFromStartRequest), Comment(rawValue: label))
            #expect(target.targetFile?.id == 40 && target.usesGroupTarget && target.isEnabled, Comment(rawValue: label))
            #expect(target.primaryLabel == group.primaryAccessibilityLabel && target.fromStartLabel == group.fromStartAccessibilityLabel, Comment(rawValue: label))
        }

        // A group whose own file is missing while the page's own file is there: the poster is off, and asks for nothing.
        var offPrimary = plainPrimary
        offPrimary.isEnabled = false
        offPrimary.fileIsMissing = true
        let missingGroup = presentation(file: other, label: "晴空物语2", primary: offPrimary)
        let off = TitleDetailCard.resumeTarget(local: plain, presentation: missingGroup, primary: offPrimary, isDrive: false,
                                               selectedGroup: nil, selectedFilm: nil)
        #expect(plainPrimary.isEnabled && !off.isEnabled)
        #expect(off.request(.resume) == nil && off.request(.fromStart) == nil && off.commandReturnRequest == nil)

        // A film-kind page (no group card): the page's own file plays.
        let film = local([file(5, "Sky Tale Film", resume: 200)], preferred: 5, kind: .film)
        let filmPrimary = TitleDetailCard.primary(local: film, missing: [])
        let filmTarget = TitleDetailCard.resumeTarget(local: film, presentation: nil, primary: filmPrimary, isDrive: false, selectedGroup: nil, selectedFilm: nil)
        #expect(same(filmTarget.request(.resume), film.continueRequest) && filmTarget.targetFile?.id == 5)

        // Nothing to resume: ⌘Return is the primary action.
        let fresh = local([file(3, "Sky Tale 03")])
        let freshPrimary = TitleDetailCard.primary(local: fresh, missing: [])
        let freshTarget = TitleDetailCard.resumeTarget(local: fresh, presentation: nil, primary: freshPrimary, isDrive: false, selectedGroup: nil, selectedFilm: nil)
        #expect(!freshPrimary.showsFromStart && freshTarget.commandReturn == .resume && same(freshTarget.commandReturnRequest, fresh.continueRequest))
    }

    @Test func driveTargetIsTheClickedFileUnlessTheGroupDoesNotContainIt() throws {
        let own = [file(1, "Sky Tale 01"), file(2, "Sky Tale 02", resume: 600)]
        let drive = local(own, preferred: 2, isDrive: true)
        let primary = TitleDetailCard.primary(local: drive, missing: [])
        let film = TitleDetailMemberFilm(id: "film-1", file: file(40, "Sky Tale 2 Film", resume: 300))
        let group = presentation(file: file(40, "Sky Tale 2 Film", resume: 300), label: "剧场版 星环", primary: primary)

        // The active group contains the clicked file: the clicked file plays, whatever the presentation says.
        let inside = TitleDetailCard.resumeTarget(local: drive, presentation: group, primary: primary, isDrive: true,
                                                  selectedGroup: nil, selectedFilm: nil)
        #expect(same(inside.request(.resume), own[1].continueRequest) && inside.targetFile?.id == 2 && !inside.usesGroupTarget)
        #expect(inside.primaryLabel == primary.title && inside.fromStartLabel == TitleDetailText.playFromStart)
        let noGroup = TitleDetailCard.resumeTarget(local: drive, presentation: nil, primary: primary, isDrive: true, selectedGroup: nil, selectedFilm: nil)
        #expect(same(noGroup.request(.resume), own[1].continueRequest) && noGroup.targetFile?.id == 2)

        // The selected group (a 剧场版 film) does not contain the clicked file: the group's own target and labels.
        let elsewhere = TitleDetailCard.resumeTarget(local: drive, presentation: group, primary: primary, isDrive: true,
                                                     selectedGroup: .films, selectedFilm: film)
        #expect(elsewhere.usesGroupTarget && elsewhere.targetFile?.id == 40)
        #expect(same(elsewhere.request(.resume), group.continueRequest) && same(elsewhere.request(.fromStart), group.playFromStartRequest))
        #expect(elsewhere.primaryLabel == group.primaryAccessibilityLabel && elsewhere.fromStartLabel == group.fromStartAccessibilityLabel)
        #expect(elsewhere.commandReturn == (primary.showsFromStart ? .fromStart : .resume))
    }

    @Test func posterIsEnabledExactlyWhenTheFileItWouldPlayIsThere() {
        let files = [file(2, "Sky Tale 02", resume: 600)]
        let page = local(files, preferred: 2)
        for missing: Set<Int64> in [[], [2]] {
            let primary = TitleDetailCard.primary(local: page, missing: missing)
            let target = TitleDetailCard.resumeTarget(local: page, presentation: nil, primary: primary, isDrive: false, selectedGroup: nil, selectedFilm: nil)
            let fileThere = page.playbackFile != nil && !missing.contains(2)
            #expect(target.isEnabled == fileThere)
            // The one play function asks for nothing when there is no file: the header's buttons, the poster and its menu share it.
            #expect((target.request(.resume) != nil) == fileThere && (target.request(.fromStart) != nil) == fileThere && (target.commandReturnRequest != nil) == fileThere)
        }
        let empty = local([])
        let none = TitleDetailCard.primary(local: empty, missing: [])
        let target = TitleDetailCard.resumeTarget(local: empty, presentation: nil, primary: none, isDrive: false, selectedGroup: nil, selectedFilm: nil)
        #expect(!target.isEnabled && target.request(.resume) == nil && target.targetFile == nil)
    }

    @Test func posterStaysAButtonAndSaysWhenThereIsNothingToPlay() {
        let page = local([file(2, "Sky Tale 02", resume: 600)], preferred: 2)
        func target(missing: Set<Int64>) -> TitleDetailCard.ResumeTarget {
            TitleDetailCard.resumeTarget(local: page, presentation: nil, primary: TitleDetailCard.primary(local: page, missing: missing), isDrive: false,
                                         selectedGroup: nil, selectedFilm: nil)
        }
        let on = target(missing: []), off = target(missing: [2])
        // The label is the primary action and the page in both states.
        #expect(Menu.accessibilityLabel(target: on, pageTitle: "晴空物语") == on.primaryLabel + FL("，") + "晴空物语")
        #expect(Menu.accessibilityLabel(target: off, pageTitle: "晴空物语") == off.primaryLabel + FL("，") + "晴空物语")
        // With no file the value is the header's own text; with a file there is none.
        #expect(Menu.accessibilityValue(target: on).isEmpty)
        #expect(Menu.accessibilityValue(target: off) == FL("找不到文件") && !Menu.accessibilityValue(target: off).isEmpty)
    }

    @Test func namedActionsAreTheEnabledArtworkAndThirdGroupItems() {
        let on = Menu.groups(.init(page: .film, primaryTitle: "播放", tileLocked: true, canAddToSeries: true))
        #expect(Menu.namedActions(on).map(\.action) == [.matchPoster, .chooseImage, .restoreAutomatic, .addToSeries])
        #expect(Menu.namedActions(on).map(\.title) == [FL("匹配海报…"), FL("选择图片…"), FL("恢复自动海报"), FL("加入剧集…")])
        // History off disables them all: none is offered to VoiceOver.
        let off = Menu.groups(.init(page: .film, primaryTitle: "播放", tileLocked: true, historyOn: false, canAddToSeries: true))
        #expect(Menu.namedActions(off).isEmpty)
        // The play group is the element's own action, never a named one.
        #expect(Menu.namedActions(Menu.groups(.init(page: .webVideo, primaryTitle: "播放"))).isEmpty)
    }

    // MARK: The season-scoped match dialog

    private func candidate(_ id: String, _ title: String, year: Int) -> ArtworkSearchCandidate {
        ArtworkSearchCandidate(service: .tmdb, providerID: id, title: title, year: year, kind: .series,
                               posterURL: URL(string: "https://example.invalid/p\(id).jpg")!)
    }

    private func backend(_ answer: ArtworkCandidateSearch) -> HomeMatchModel.Backend {
        .init(search: { _, _, _ in answer }, poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: {})
    }

    @Test func dialogTitleAndScopeLineFollowTheScope() {
        let anchor = candidate("100", "晴空物语", year: 2009)
        let season = HomeMatchScope(folderName: "第二季", fileCount: 13, season: 2, anchor: anchor)
        #expect(season.title == FL("匹配本季") && season.title == "匹配本季")
        #expect(season.line == "只改“第二季”文件夹里的 13 集，其他季不变。")
        #expect(season.badge == "作为第 2 季")
        var unitPage = season
        unitPage.isUnitPage = true
        #expect(unitPage.title == FL("匹配海报") && unitPage.line == season.line, "a unit's own page keeps 匹配海报 and says the scope too")
        // No folder name: no line.
        #expect(HomeMatchScope(folderName: "", fileCount: 3, season: 2, anchor: anchor).line == nil)
    }

    @Test func folderNameIsCutAtFortyCharacters() {
        let exactly = String(repeating: "雾", count: 40)
        #expect(HomeMatchScope.truncated(exactly) == exactly)
        let long = String(repeating: "雾", count: 41)
        let cut = HomeMatchScope.truncated(long)
        #expect(cut.count == 40 && cut.hasSuffix("…") && cut.hasPrefix(String(repeating: "雾", count: 39)))
        let scope = HomeMatchScope(folderName: long, fileCount: 12, season: 3, anchor: candidate("100", "晴空物语", year: 2009))
        #expect(scope.line == "只改“\(cut)”文件夹里的 12 集，其他季不变。")
        #expect(scope.line?.contains(long) == false)
    }

    @Test func theAnchorEntryIsListedOnceWithItsBadge() {
        let anchor = candidate("100", "晴空物语", year: 2009)
        let a = candidate("200", "晴空物语2", year: 2013), b = candidate("201", "晴空物语：浮岛篇", year: 2015), c = candidate("202", "晴空物语 外传", year: 2012)
        // Not among the results: right after the first row.
        let inserted = HomeMatchModel.arranged(suggested: [], results: [a, b, c], anchor: anchor)
        #expect(inserted.map(\.id) == [a.id, anchor.id, b.id, c.id])
        // Among the results: where the search put it, not twice.
        let kept = HomeMatchModel.arranged(suggested: [], results: [a, b, anchor, c], anchor: anchor)
        #expect(kept.map(\.id) == [a.id, b.id, anchor.id, c.id])
        // Suggested and results overlap: still once.
        let both = HomeMatchModel.arranged(suggested: [anchor, a], results: [a, anchor, b], anchor: anchor)
        #expect(both.map(\.id) == [anchor.id, a.id, b.id])
        // An empty answer still lists the anchor; without an anchor nothing changes.
        #expect(HomeMatchModel.arranged(suggested: [], results: [], anchor: anchor).map(\.id) == [anchor.id])
        #expect(HomeMatchModel.arranged(suggested: [], results: [a, b], anchor: nil).map(\.id) == [a.id, b.id])

        let scope = HomeMatchScope(folderName: "第二季", fileCount: 13, season: 2, anchor: anchor)
        let model = HomeMatchModel(title: "晴空物语2", year: nil, kind: .series, phase: .results, candidates: [a, b], scope: scope, backend: backend(.init(state: .searched, candidates: [], failedServices: [])))
        #expect(model.candidates.filter { model.isAnchor($0) }.count == 1 && model.candidates.map(\.id) == [a.id, anchor.id, b.id])
        #expect(model.isAnchor(anchor) && !model.isAnchor(a))
    }

    @Test func searchKeepsTheAnchorEntryInEveryState() async {
        let anchor = candidate("100", "晴空物语", year: 2009)
        let a = candidate("200", "晴空物语2", year: 2013)
        let scope = HomeMatchScope(folderName: "第二季", fileCount: 13, season: 2, anchor: anchor)
        func run(_ answer: ArtworkCandidateSearch, scoped: Bool = true) async -> HomeMatchModel {
            let model = HomeMatchModel(title: "晴空物语2", year: nil, kind: .series, phase: .idle, scope: scoped ? scope : nil, backend: backend(answer))
            await model.search()
            return model
        }
        let found = await run(.init(state: .searched, candidates: [a], failedServices: []))
        #expect(found.phase == .results && found.candidates.map(\.id) == [a.id, anchor.id])
        // The phase says what the search found (the dialog draws the notice under the anchor's row); the anchor's entry is always a row.
        let nothing = await run(.init(state: .searched, candidates: [], failedServices: []))
        #expect(nothing.phase == .empty && nothing.candidates.map(\.id) == [anchor.id], "the anchor's entry is always offered")
        let failed = await run(.init(state: .searched, candidates: [], failedServices: [.tmdb]))
        #expect(failed.phase == .failed && failed.candidates.map(\.id) == [anchor.id])
        let off = await run(.init(state: .matchingOff, candidates: [], failedServices: []))
        #expect(off.phase == .matchingOff && off.candidates.map(\.id) == [anchor.id])
        let noServices = await run(.init(state: .noServices, candidates: [], failedServices: []))
        #expect(noServices.phase == .noServices && noServices.candidates.map(\.id) == [anchor.id])
        let history = await run(.init(state: .historyOff, candidates: [], failedServices: []))
        #expect(history.phase == .historyOff, "history off still says so")
        // Unscoped dialogs behave as before.
        let plain = await run(.init(state: .searched, candidates: [], failedServices: []), scoped: false)
        #expect(plain.phase == .empty && plain.candidates.isEmpty)
        let plainOff = await run(.init(state: .matchingOff, candidates: [], failedServices: []), scoped: false)
        #expect(plainOff.phase == .matchingOff)
    }

    @Test func turningMatchingOnRunsTheSearchAndKeepsTheAnchorInTheList() async {
        final class Switch: @unchecked Sendable { var on = false }
        let flag = Switch()
        let anchor = candidate("100", "晴空物语", year: 2009)
        let a = candidate("200", "晴空物语2", year: 2013)
        let scope = HomeMatchScope(folderName: "第二季", fileCount: 13, season: 2, anchor: anchor)
        let backend = HomeMatchModel.Backend(
            search: { _, _, _ in flag.on ? .init(state: .searched, candidates: [anchor, a], failedServices: []) : .init(state: .matchingOff, candidates: [], failedServices: []) },
            poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: { flag.on = true })
        let model = HomeMatchModel(title: "晴空物语2", year: nil, kind: .series, phase: .idle, scope: scope, backend: backend)
        await model.search()
        #expect(model.phase == .matchingOff && model.candidates.map(\.id) == [anchor.id])
        await model.turnOnMatching()
        #expect(model.phase == .results)
        #expect(model.candidates.map(\.id) == [anchor.id, a.id] && model.candidates.filter { model.isAnchor($0) }.count == 1)
    }

    @Test func dialogStartsOnTheContextOfThePageForTheThreeCases() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        // 1. A folder season N >= 2, not split: the unit's own alternate title.
        let model = try await r.page(anchorKey)
        model.select(season: .numbered(2))
        let folder = try #require(model.unitMatchContext())
        let scope = try #require(HomeMatchDialog.scope(for: folder, isUnitPage: false))
        #expect(scope.title == "匹配本季" && scope.line == "只改“第二季”文件夹里的 13 集，其他季不变。" && scope.season == 2)
        #expect(folder.initialQuery == "Sky Tale 2" && scope.anchor == folder.anchorCandidate)
        // 2. The split unit's related segment: its stored matched title.
        try r.decide()
        let split = try await r.page(anchorKey)
        split.select(season: .related(key: unitKey))
        let related = try #require(split.unitMatchContext())
        #expect(related.initialQuery == "晴空物语2")
        #expect(HomeMatchDialog.scope(for: related, isUnitPage: false)?.title == "匹配本季")
        // 3. The unit's own page: 匹配海报, same unit scope and anchor entry.
        let unitPage = try await r.page(unitKey)
        let own = try #require(unitPage.unitMatchContext())
        let ownScope = try #require(HomeMatchDialog.scope(for: own, isUnitPage: true))
        #expect(ownScope.title == "匹配海报" && own.initialQuery == "晴空物语2" && ownScope.fileCount == 13 && ownScope.anchor == own.anchorCandidate)
        #expect(own.anchorCandidate != nil)
    }

    @Test func rowChoiceTellsTheAnchorRowFromTheOthers() {
        let anchor = candidate("100", "晴空物语", year: 2009)
        let other = candidate("200", "晴空物语2", year: 2013)
        let scope = HomeMatchScope(folderName: "第二季", fileCount: 13, season: 2, anchor: anchor)
        let onAnchor = HomeMatchDialog.choice(of: anchor, in: scope)
        #expect(onAnchor.isAnchor && onAnchor.candidate.id == anchor.id)
        let onOther = HomeMatchDialog.choice(of: other, in: scope)
        #expect(!onOther.isAnchor && onOther.candidate.id == other.id)
        #expect(!HomeMatchDialog.choice(of: anchor, in: nil).isAnchor, "an unscoped dialog has no anchor row")
    }

    // MARK: Merging back, and the page that replaces the unit's

    @Test func choosingTheAnchorOnTheUnitPageMergesAndReportsTheSeason() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        try r.decide()
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013, locked: true)
        let unitPage = try await r.page(unitKey)
        let context = try #require(unitPage.unitMatchContext())
        let scope = try #require(HomeMatchDialog.scope(for: context, isUnitPage: true))
        // The dialog's model: the row of the anchor is the one `choose` is told is the anchor's.
        let chosen = ChosenLog()
        let anchorID = scope.anchor.id
        let backend = HomeMatchModel.Backend(search: { _, _, _ in .init(state: .searched, candidates: [], failedServices: []) }, poster: { _ in nil },
                                             choose: { picked in
                                                 await chosen.note(picked.id, isAnchor: picked.id == anchorID)
                                                 return .success(())
                                             }, turnOnMatching: {})
        let model = HomeMatchModel(title: context.initialQuery, year: nil, kind: .series, phase: .results, candidates: [], scope: scope, backend: backend)
        let anchorRow = try #require(model.candidates.first { model.isAnchor($0) })
        #expect(await model.choose(anchorRow))
        let entries = await chosen.entries
        #expect(entries.count == 1 && entries.first?.isAnchor == true)
        // The same pick through the page model writes the locked merge and says where to go.
        let outcome = await unitPage.matchSelectedUnit(anchorRow, isAnchorCandidate: true)
        #expect(outcome == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .merge)
    }

    @Test func mergeBackReplacesTheTopOfTheStackAndTheBackPillStillReturns() {
        for origin in [HomePage.home, .recents] {
            var navigation = HomeNavigation()
            navigation.select(origin)
            navigation.openTitle(key: unitKey)
            #expect(navigation.route == .title(key: unitKey, from: origin))
            navigation.replaceTitle(key: anchorKey, selectingSeason: 2)
            #expect(navigation.route == .title(key: anchorKey, from: origin), "the unit's page is replaced, not stacked")
            #expect(navigation.focusKey == anchorKey)
            #expect(navigation.pendingSeason == HomeNavigation.PendingSeason(key: anchorKey, season: 2))
            // The page asks for its season once, and only for its own key.
            #expect(navigation.takePendingSeason(for: unitKey) == nil && navigation.pendingSeason != nil)
            #expect(navigation.takePendingSeason(for: anchorKey) == 2)
            #expect(navigation.takePendingSeason(for: anchorKey) == nil)
            // Back goes where the user came from, not to the unit's page.
            let wentBack = navigation.back()
            #expect(wentBack)
            #expect(navigation.route == HomeRoute.root(of: origin) && navigation.pendingRestore == anchorKey)
        }
        // Back before the page took its season spends the request.
        var left = HomeNavigation()
        left.openTitle(key: unitKey)
        left.replaceTitle(key: anchorKey, selectingSeason: 2)
        left.back()
        #expect(left.pendingSeason == nil)
        // Outside a title page it just opens the page.
        var home = HomeNavigation()
        home.replaceTitle(key: anchorKey, selectingSeason: nil)
        #expect(home.route == .title(key: anchorKey, from: .home) && home.pendingSeason == nil)
    }

    @Test func mergeBackNeverPassesThroughHome() throws {
        for origin in [HomePage.home, .recents] {
            var navigation = HomeNavigation()
            navigation.select(origin)
            navigation.openTitle(key: unitKey)
            // The merge is being written: the unit leaves the library, and the home page's stale-page check must not go back.
            navigation.beginReplacingTitle()
            let dropped = navigation.dropMissingTitle()
            #expect(!dropped && navigation.route == .title(key: unitKey, from: origin) && navigation.pendingRestore == nil)
            navigation.replaceTitle(key: anchorKey, selectingSeason: 2)
            #expect(navigation.route == .title(key: anchorKey, from: origin), "the sequence ends on the anchor's page, opened from where the user came")
            #expect(navigation.pendingRestore == nil && !navigation.isReplacingTitle)
            #expect(navigation.pendingSeason == HomeNavigation.PendingSeason(key: anchorKey, season: 2))
            #expect(navigation.back() && navigation.route == HomeRoute.root(of: origin))
        }
        // A merge that did not replace the page (it stayed split, or failed): the stale-page check works again.
        var kept = HomeNavigation()
        kept.openTitle(key: unitKey)
        kept.beginReplacingTitle()
        kept.endReplacingTitle()
        let droppedAfterAll = kept.dropMissingTitle()
        #expect(droppedAfterAll && kept.route == .home)
        // If the page had been left first anyway, the replacement leaves no restore behind and opens from the page it came from.
        var late = HomeNavigation()
        late.select(.recents)
        late.openTitle(key: unitKey)
        let lateDrop = late.dropMissingTitle()
        #expect(lateDrop && late.pendingRestore == unitKey)
        late.replaceTitle(key: anchorKey, selectingSeason: 2)
        #expect(late.route == .title(key: anchorKey, from: .recents) && late.pendingRestore == nil)
        // The user went elsewhere while the merge was written: another title opened, or Home.
        var elsewhere = HomeNavigation()
        elsewhere.openTitle(key: unitKey)
        elsewhere.beginReplacingTitle()
        elsewhere.openTitle(key: "雾港的回声|2015")
        #expect(!elsewhere.isReplacingTitle)
        let replacedElsewhere = elsewhere.replaceTitle(ifShowing: unitKey, with: anchorKey, selectingSeason: 2)
        elsewhere.endReplacingTitle()
        #expect(!replacedElsewhere && elsewhere.route == .title(key: "雾港的回声|2015", from: .home) && elsewhere.pendingSeason == nil)
        var wentBack = HomeNavigation()
        wentBack.openTitle(key: unitKey)
        wentBack.beginReplacingTitle()
        let backed = wentBack.back()
        #expect(backed && !wentBack.isReplacingTitle)
        let replacedHome = wentBack.replaceTitle(ifShowing: unitKey, with: anchorKey, selectingSeason: 2)
        wentBack.endReplacingTitle()
        #expect(!replacedHome && wentBack.route == .home && wentBack.pendingSeason == nil, "the anchor is not opened unasked")
        // The page still shown is replaced.
        var shown = HomeNavigation()
        shown.openTitle(key: unitKey)
        shown.beginReplacingTitle()
        let replacedShown = shown.replaceTitle(ifShowing: unitKey, with: anchorKey, selectingSeason: 2)
        #expect(replacedShown && shown.route == .title(key: anchorKey, from: .home))
        // A standalone page opened meanwhile also ends it.
        var standalone = HomeNavigation()
        standalone.openTitle(key: unitKey)
        standalone.beginReplacingTitle()
        standalone.openStandaloneTitle(try tile(locked: false))
        #expect(!standalone.isReplacingTitle)
        // Without a title page there is nothing to protect.
        var home = HomeNavigation()
        home.beginReplacingTitle()
        #expect(!home.isReplacingTitle)
    }

    @Test func aPendingSeasonDoesNotOutliveItsPage() throws {
        var navigation = HomeNavigation()
        navigation.openTitle(key: unitKey)
        navigation.replaceTitle(key: anchorKey, selectingSeason: 2)
        #expect(navigation.pendingSeason != nil)
        // Playback of another source takes the page away.
        navigation.mediaChanged(url: URL(fileURLWithPath: "/fixture/elsewhere.mkv"), hasMedia: true)
        #expect(navigation.route == .home && navigation.pendingSeason == nil)
        navigation.openTitle(key: anchorKey)
        #expect(navigation.pendingSeason == nil && navigation.takePendingSeason(for: anchorKey) == nil)
        // Opening a page by any route drops a request nobody took.
        navigation.replaceTitle(key: anchorKey, selectingSeason: 3)
        navigation.openTitle(key: anchorKey)
        #expect(navigation.pendingSeason == nil)
        navigation.replaceTitle(key: anchorKey, selectingSeason: 3)
        navigation.openStandaloneTitle(try tile(locked: false))
        #expect(navigation.pendingSeason == nil)
        // The non-title branch of replaceTitle still sets it after opening the page.
        var home = HomeNavigation()
        home.replaceTitle(key: anchorKey, selectingSeason: 2)
        #expect(home.pendingSeason == HomeNavigation.PendingSeason(key: anchorKey, season: 2))
    }

    @Test func seasonIDIsResolvedFromTheGivenPageContent() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        let page = try await r.page(anchorKey)
        #expect(TitleDetailModel.seasonID(forFolderSeason: 2, in: page.local) == .numbered(2))
        #expect(TitleDetailModel.seasonID(forFolderSeason: 7, in: page.local) == nil)
        // The split unit's related group, once the page has it; before that (the old content) nothing.
        let before = page.local
        try r.decide()
        let split = try await r.page(anchorKey)
        #expect(TitleDetailModel.seasonID(forFolderSeason: 2, in: split.local) == .related(key: unitKey))
        #expect(TitleDetailModel.seasonID(forFolderSeason: 2, in: before) == .numbered(2), "the content from before the decision still has the numbered season")
        #expect(TitleDetailModel.seasonID(forFolderSeason: 5, in: before) == nil)
    }

    @Test func theAnchorsPageHasTheSeasonTheUnitWasAfterTheMerge() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        try r.decide()
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013, locked: true)
        let unitPage = try await r.page(unitKey)
        let anchor = try #require(unitPage.unitMatchContext()?.anchorCandidate)
        _ = await unitPage.matchSelectedUnit(anchor, isAnchorCandidate: true)
        let anchorPage = try await r.page(anchorKey)
        #expect(anchorPage.seasonID(forFolderSeason: 2) == .numbered(2))
        anchorPage.select(season: try #require(anchorPage.seasonID(forFolderSeason: 2)))
        #expect(anchorPage.selectedSeason == .numbered(2) && anchorPage.selectedUnitScope == seasonTwo)
    }

    // MARK: The tile menu follows "locked"

    private func tile(locked: Bool) throws -> HomeTitle {
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let identity = HomeIdentity(title: "晴空物语", season: 1, episode: 1, kind: .episode, seriesKey: anchorKey, source: .nfo, userLocked: locked,
                                    matchedTitle: "晴空物语", matchedYear: 2009, artworkSource: .online, provider: "tmdb", providerID: "100",
                                    contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]))
        let row = HomeMediaRow(mediaID: 1, url: URL(fileURLWithPath: "/fixture/晴空物语/Sky Tale 01.mkv"), libraryTitle: "Sky Tale 01", duration: 1440,
                               lastPlayed: HomeFixtures.epoch, resumePosition: 100, identity: identity)
        return try #require(builder.build(rows: [row]).allTitles.first)
    }

    @Test func tileMenuOffersRestoreForAHandMatchedTile() throws {
        func restores(_ groups: [[HomeTitleAction]]) -> Bool { groups.flatMap { $0 }.contains(.restoreAutomatic) }
        // The one helper the wall tile, the hero poster and the hero strip use, for the context menu and the menu key alike.
        let art = HomeArt()   // no user image: the poster's own source is not .user
        let plain = try tile(locked: false)
        #expect(!plain.isUserLocked && !art.isLocked(plain))
        #expect(!restores(art.menuGroups(for: plain, canAddToSeries: false)))
        let matched = try tile(locked: true)
        #expect(matched.isUserLocked, "a hand match locks the tile")
        #expect(restores(art.menuGroups(for: matched, canAddToSeries: false)))
        // A user image alone still locks it.
        var imageOnly = HomeArt()
        imageOnly.source = .user
        #expect(imageOnly.isLocked(plain) && restores(imageOnly.menuGroups(for: plain, canAddToSeries: false)))
        // The helper adds nothing else: it is the title action table.
        #expect(art.menuGroups(for: matched, canAddToSeries: false) == HomeTitleAction.groups(for: matched, isLocked: true))
        #expect(art.menuGroups(for: plain, canAddToSeries: false) == HomeTitleAction.groups(for: plain, isLocked: false))
    }

    // MARK: The compact page menu on the drive page

    @Test func compactPageMenuNamesTheDrivePage() {
        let onDrives = HomeTopRow.pageMenuItems(page: .drives)
        #expect(onDrives.map(\.0) == [.home, .recents, .drives])
        #expect(onDrives.first { $0.0 == .drives }?.1 == FL("NAS 与媒体库"))
        #expect(onDrives.allSatisfy { $0.1 != "drives" && !$0.1.isEmpty })
        // The two pages of the switch are all it offers elsewhere.
        for page in [HomePage.home, .recents] {
            let items = HomeTopRow.pageMenuItems(page: page)
            #expect(items.map(\.0) == [.home, .recents] && items.map(\.1) == [FL("首页"), FL("最近播放")])
        }
    }

    @Test func compactPageMenuNamesTheVodPageOnlyWhileTheMasterSwitchIsOn() {
        let on = HomeTopRow.pageMenuItems(page: .vod, vodEnabled: true)
        #expect(on.map(\.0) == [.home, .recents, .vod])
        #expect(on.first { $0.0 == .vod }?.1 == FL("影视"))
        #expect(on.allSatisfy { $0.1 != "vod" && !$0.1.isEmpty })
        // With the switch off the row does not exist, and the other pages never list it.
        #expect(HomeTopRow.pageMenuItems(page: .vod, vodEnabled: false).map(\.0) == [.home, .recents])
        for page in [HomePage.home, .recents, .drives] {
            #expect(!HomeTopRow.pageMenuItems(page: page, vodEnabled: true).map(\.0).contains(.vod))
        }
    }

    // MARK: The five strings

    private static let newKeys = ["匹配本季…", "匹配本季", "只改“%@”文件夹里的 %@ 集，其他季不变。", "作为第 %@ 季", "恢复本季自动识别"]

    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func theFiveStringsAreInEveryTableAndTranslated(language: FlayerL10n.Language) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: String])
        let catalog = (root["catalog"] as? [String: String]) ?? [:]
        for key in Self.newKeys {
            let value = try #require(strings[key], "\(language.rawValue): \(key) is not under \"strings\"")
            #expect(catalog[key] == nil)
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(value != key, "\(language.rawValue): \(key) is translated, not left as the source text")
            #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(language.rawValue): placeholders of \(key)")
        }
        // The lookup itself: no fallback to the Chinese source (zh-Hant differs from it in the characters).
        FlayerL10n.$override.withValue(language) {
            #expect(FL("匹配本季…") != "匹配本季…" && FL("匹配本季") != "匹配本季" && FL("恢复本季自动识别") != "恢复本季自动识别", "\(language.rawValue)")
            let line = FL("只改“\(verbatim: "第二季")”文件夹里的 \(13) 集，其他季不变。")
            #expect(line.contains("第二季") && line.contains("13"), "\(language.rawValue): \(line)")
            #expect(line != "只改“第二季”文件夹里的 13 集，其他季不变。", "\(language.rawValue): the scope line differs from its source")
            // One file reads right: the count is not tied to a plural noun.
            let single = FL("只改“\(verbatim: "第二季")”文件夹里的 \(1) 集，其他季不变。")
            for plural in ["1 episodes", "1 Folgen", "1 episodios", "1 épisodes", "1 episódios"] { #expect(!single.contains(plural), "\(language.rawValue): \(single)") }
            let badge = FL("作为第 \(2) 季")
            #expect(badge.contains("2") && badge != "作为第 2 季", "\(language.rawValue): the badge differs from its source")
        }
    }

    @Test func theFiveStringsFormOneBlockInTheSpecsOrder() throws {
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
            let text = try String(contentsOf: url, encoding: .utf8)
            let positions = Self.newKeys.compactMap { text.range(of: "\"\($0)\":")?.lowerBound }
            #expect(positions.count == 5, "\(language.rawValue)")
            #expect(positions == positions.sorted(), "\(language.rawValue): the block keeps the spec's order")
        }
    }
}
