import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// The draft of the smart-playlist form: conversion to and from the stored rule, counting, checking, editing and the failure table.
@Suite("Smart playlist draft rules", .serialized)
@MainActor struct SmartPlaylistDraftRulesTests {
    typealias Rules = SmartPlaylistDraftRules
    typealias Draft = SmartPlaylistDraft

    private func condition(_ kind: Draft.Condition.Kind) -> Draft.Item { .condition(.init(kind: kind)) }

    private func draft(name: String = "没看完的短片", match: Draft.Match = .all, _ items: [Draft.Item]) -> Draft {  // l10n-ignore
        Draft(name: name, root: .init(match: match, items: items))
    }

    private func definition(_ rule: SmartPlaylistRule, name: String = "没看完的短片") -> SmartPlaylistDefinition {  // l10n-ignore
        SmartPlaylistDefinition(summary: SmartPlaylistSummary(id: UUID(), name: name, revision: 3), rule: rule)
    }

    // MARK: Round trips

    @Test func everyKindOfConditionSurvivesTheTripThroughTheForm() throws {
        let rule = SmartPlaylistRule.all([
            .watch(.unwatched), .watch(.watched), .watch(.neverPlayed), .watch(.inProgress),
            .durationLessThan(seconds: 1_800), .durationAtLeast(seconds: 7_200),
            .addedWithin(days: 7), .playedWithin(days: 30), .kind(.video), .kind(.audio),
        ])
        let back = try Rules.rule(from: Rules.draft(from: definition(rule))).get()
        #expect(back == rule)
    }

    @Test func aGroupAndADeepForeignRuleAreWrittenBackAsTheyWere() throws {
        let nested = SmartPlaylistRule.any([
            .kind(.video),
            .all([.watch(.unwatched), .any([.addedWithin(days: 3), .all([.playedWithin(days: 9)])])]),
        ])
        let rule = SmartPlaylistRule.all([.durationLessThan(seconds: 3_600), nested])
        let draft = Rules.draft(from: definition(rule))
        #expect(try Rules.rule(from: draft).get() == rule)
        #expect(Rules.nodeCount(draft) == 10)
    }

    @Test func aStoredRuleThatIsNotAGroupBecomesAnAllGroupOfOne() throws {
        let draft = Rules.draft(from: definition(.kind(.audio)))
        #expect(draft.root.match == .all && draft.root.items.count == 1)
        #expect(try Rules.rule(from: draft).get() == .all([.kind(.audio)]))
    }

    @Test func theNameComesFromTheStoredSummary() {
        #expect(Rules.draft(from: definition(.all([.kind(.video)]), name: "晚上听的音乐")).name == "晚上听的音乐")  // l10n-ignore
    }

    @Test func aNewDraftIsOneStartingConditionAndAnEmptyName() throws {
        let new = Rules.newDraft()
        #expect(new.name.isEmpty)
        #expect(Rules.nodeCount(new) == 2)
        #expect(try Rules.rule(from: Draft(name: "x", root: new.root)).get() == .all([.watch(.unwatched)]))
        #expect(Rules.issues(new) == [.nameEmpty])
    }

    // MARK: Durations

    @Test func durationsAreShownInHoursWhenWholeAndInMinutesRoundedUpOtherwise() {
        #expect(Rules.durationDisplay(seconds: 3_600) == (1, .hours))
        #expect(Rules.durationDisplay(seconds: 7_200) == (2, .hours))
        #expect(Rules.durationDisplay(seconds: 1_800) == (30, .minutes))
        #expect(Rules.durationDisplay(seconds: 5_400) == (90, .minutes))
        #expect(Rules.durationDisplay(seconds: 90) == (2, .minutes))
        #expect(Rules.durationDisplay(seconds: 60) == (1, .minutes))
        #expect(Rules.durationDisplay(seconds: 1) == (1, .minutes))
    }

    @Test func aDurationThatIsNotWholeMinutesIsSavedAsTheRoundedUpShownValue() throws {
        let draft = Rules.draft(from: definition(.all([.durationLessThan(seconds: 90)])))
        guard case .condition(let condition) = draft.root.items[0] else { Issue.record("not a condition"); return }
        #expect(condition.kind == .duration(shorter: true, value: "2", unit: .minutes))
        #expect(try Rules.rule(from: draft).get() == .all([.durationLessThan(seconds: 120)]))
    }

    @Test func minutesAndHoursBecomeSeconds() throws {
        let rule = try Rules.rule(from: draft([condition(.duration(shorter: false, value: "2", unit: .hours)),
                                               condition(.duration(shorter: true, value: "45", unit: .minutes))])).get()
        #expect(rule == .all([.durationAtLeast(seconds: 7_200), .durationLessThan(seconds: 2_700)]))
    }

    @Test func russianConditionRowsUseNaturalWidthsAtTheMinimumEditorWidth() {
        FlayerL10n.$override.withValue(.ru) {
            // These widths leave room for the same form margins and one nested group's bar and indent.
            let wide = FlayerMetrics.smartPlaylistEditorSize.width - 2 * (FlayerMetrics.settingsCardInset + FlayerSpace.control)
            let minimum = FlayerMetrics.smartPlaylistEditorMinimumWidth - 2 * (FlayerMetrics.settingsCardInset + FlayerSpace.control)
            let nested = minimum - 2 * FlayerMetrics.smartPlaylistGroupIndent - FlayerMetrics.selectionOutlineWidth
            let oneLine = FlayerMetrics.compactFieldHeight
            let twoLines = oneLine * 2 + FlayerSpace.sm

            @MainActor
            func height(_ kind: Draft.Condition.Kind, width: CGFloat) -> CGFloat {
                let item = Draft.Condition(kind: kind)
                let data = SmartPlaylistRuleEditorData(draft: draft([.condition(item)]), isNew: false)
                let row = SmartPlaylistConditionRow(condition: item, data: data, actions: .init())
                return NSHostingView(rootView: row.frame(width: width, alignment: .leading)).fittingSize.height
            }

            #expect(Rules.title(shorter: true) == "короче")
            #expect(Rules.title(Draft.Unit.minutes) == "мин.")
            #expect(FL("在最近").lowercased() == "за последние")
            let duration = Draft.Condition.Kind.duration(shorter: true, value: "30", unit: .minutes)
            let played = Draft.Condition.Kind.played(days: "30")
            for kind in [duration, .added(days: "7"), played] {
                #expect(abs(height(kind, width: wide) - oneLine) < 1)
                for width in [minimum, nested] {
                    let measured = height(kind, width: width)
                    #expect(abs(measured - oneLine) < 1 || abs(measured - twoLines) < 1, "Not all text fits in its own line: \(kind), \(width) pt, height \(measured).")
                }
            }
            #expect(abs(height(played, width: nested) - twoLines) < 1)
        }
    }

    @Test func openingFocusDistinguishesNewAndExistingListsAndFindsTheFirstNestedCondition() {
        let first = Draft.Condition(kind: .media(.video))
        let second = Draft.Condition(kind: .watch(.unwatched))
        let existing = draft([.group(.init(match: .any, items: [.condition(first)])), .condition(second)])
        #expect(SmartPlaylistEditorFocus.initial(for: existing, isNew: true) == .name)
        #expect(SmartPlaylistEditorFocus.initial(for: existing, isNew: false) == .field(first.id))
        #expect(SmartPlaylistEditorFocus.initial(for: draft([.condition(second)]), isNew: false) == .field(second.id))
        #expect(SmartPlaylistEditorFocus.initial(for: draft([]), isNew: false) == .name)
    }

    // MARK: Counting and limits

    @Test func theNodeCountIncludesTheRootAndEveryGroup() {
        #expect(Rules.nodeCount(SmartPlaylistRuleEditorFixture.groupedDraft) == 8)
        #expect(Rules.nodeCount(draft([])) == 1)
        #expect(Rules.nodeCount(draft([condition(.media(.video))])) == 2)
    }

    @Test func thirtyTwoNodesAreTheLimitAndTheAddButtonsStopThere() {
        var current = draft([condition(.media(.video))])
        while Rules.canAddCondition(current) { current = Rules.addingCondition(current) }
        #expect(Rules.nodeCount(current) == 32)
        #expect(Rules.issues(current) == [])
        #expect(!Rules.canAddCondition(current) && !Rules.canAddGroup(current))
        #expect(Rules.addingCondition(current) == current)
        #expect(Rules.addingGroup(current) == current)
        #expect(Rules.countText(current) == FL("已达到 32 项的上限。"))
    }

    @Test func aGroupNeedsRoomForItsOneConditionToo() {
        var current = draft([condition(.media(.video))])
        while Rules.nodeCount(current) < 31 { current = Rules.addingCondition(current) }
        #expect(Rules.canAddCondition(current))
        #expect(!Rules.canAddGroup(current))
        #expect(Rules.addingGroup(current) == current)
    }

    @Test func moreThanThirtyTwoNodesIsAnIssueAndNoRule() {
        var over = draft((0..<32).map { _ in condition(.media(.video)) })
        #expect(Rules.nodeCount(over) == 33)
        #expect(Rules.issues(over).contains(.tooManyNodes))
        if case .success = Rules.rule(from: over) { Issue.record("a rule came out of 33 nodes") }
        over.root.items.removeLast()
        #expect(!Rules.issues(over).contains(.tooManyNodes))
    }

    @Test func theCountTextNamesTheCountAndTheLimit() {
        #expect(Rules.countText(SmartPlaylistRuleEditorFixture.groupedDraft) == FL("共 \(8) 项，最多 32 项"))
    }

    // MARK: Checking

    @Test func theNameIsCheckedTheWayTheBackEndDoes() {
        #expect(Rules.nameIssue("") == .nameEmpty)
        #expect(Rules.nameIssue("   \u{3000} ") == .nameEmpty)
        #expect(Rules.nameIssue("没看完的短片") == nil)  // l10n-ignore
        #expect(Rules.nameIssue(String(repeating: "片", count: 100)) == nil)
        #expect(Rules.nameIssue(String(repeating: "片", count: 101)) == .nameInvalid)
        #expect(Rules.nameIssue(" " + String(repeating: "a", count: 100) + " ") == nil)
        #expect(Rules.nameIssue("两行\n名字") == .nameInvalid)  // l10n-ignore
        #expect(Rules.nameIssue("tab\tname") == .nameInvalid)
        #expect(Rules.nameIssue(String(repeating: "a", count: 513)) == .nameInvalid)
    }

    @Test func theNameRulesAgreeWithTheServiceForTheBoundaries() throws {
        let rig = try HomeLibraryRig(label: "draft-names")
        defer { rig.finish() }
        let service = try SmartPlaylistService(library: rig.library, scope: .local, current: { SmartPlaylistAccess(scope: .local, privacy: .standard) })
        let rule = SmartPlaylistRule.all([.kind(.video)])
        for name in ["", "  ", "ok", String(repeating: "片", count: 100), String(repeating: "片", count: 101), "a\nb"] {
            let ours = Rules.nameIssue(name)
            let theirs: SmartPlaylistError? = { do { _ = try service.save(name: name, rule: rule); return nil } catch let error as SmartPlaylistError { return error } catch { return .databaseUnavailable } }()
            #expect((ours == nil) == (theirs == nil), "name \(name.debugDescription): ours \(String(describing: ours)), theirs \(String(describing: theirs))")
        }
    }

    @Test func numbersOutsideTheRangesAreIssuesOnTheirRow() {
        func issues(_ kind: Draft.Condition.Kind) -> [SmartPlaylistDraftIssue] {
            let item = Draft.Condition(kind: kind)
            let found = Rules.issues(draft([.condition(item)]))
            #expect(found.allSatisfy { $0 == .duration(item.id) || $0 == .days(item.id) })
            return found
        }
        #expect(issues(.duration(shorter: true, value: "0", unit: .minutes)).count == 1)
        #expect(issues(.duration(shorter: true, value: "", unit: .minutes)).count == 1)
        #expect(issues(.duration(shorter: true, value: "525601", unit: .minutes)).count == 1)
        #expect(issues(.duration(shorter: true, value: "525600", unit: .minutes)).isEmpty)
        #expect(issues(.duration(shorter: false, value: "8761", unit: .hours)).count == 1)
        #expect(issues(.duration(shorter: false, value: "8760", unit: .hours)).isEmpty)
        #expect(issues(.added(days: "0")).count == 1)
        #expect(issues(.played(days: "3651")).count == 1)
        #expect(issues(.added(days: "3650")).isEmpty)
        #expect(issues(.played(days: "1")).isEmpty)
        #expect(issues(.added(days: "abc")).count == 1)
    }

    @Test func anEmptyTopLevelIsAnIssueAndAnEmptyInnerGroupToo() {
        #expect(Rules.issues(draft([])).contains(.noConditions))
        let inner = Draft.Group(match: .any, items: [])
        #expect(Rules.issues(draft([.group(inner)])).contains(.emptyGroup(inner.id)))
    }

    @Test func eachIssueHasItsSentenceExceptTheEmptyName() {
        #expect(Rules.text(for: .nameEmpty) == nil)
        for issue in [SmartPlaylistDraftIssue.nameInvalid, .noConditions, .duration(UUID()), .days(UUID()), .tooManyNodes, .emptyGroup(UUID())] {
            #expect(Rules.text(for: issue)?.isEmpty == false)
        }
    }

    // MARK: Editing

    @Test func aFieldChangeReplacesTheConditionAndKeepsTheDaysBetweenAddedAndPlayed() {
        let original = Draft.Condition(kind: .added(days: "12"))
        let start = draft([.condition(original)])
        let changed = Rules.updating(start, condition: original.id) { $0.kind = Rules.defaultKind(for: .played, keeping: $0.kind) }
        #expect(changed.root.items == [.condition(.init(id: original.id, kind: .played(days: "12")))])
        let toDuration = Rules.updating(start, condition: original.id) { $0.kind = Rules.defaultKind(for: .duration, keeping: $0.kind) }
        #expect(toDuration.root.items == [.condition(.init(id: original.id, kind: .duration(shorter: true, value: "30", unit: .minutes)))])
    }

    @Test func removingTheLastItemOfAGroupRemovesTheGroup() {
        let inner = Draft.Condition(kind: .media(.video))
        let group = Draft.Group(match: .any, items: [.condition(inner)])
        let start = draft([condition(.watch(.watched)), .group(group)])
        let removed = Rules.removing(start, item: inner.id)
        #expect(removed.root.items.count == 1)
        #expect(Rules.nodeCount(removed) == 2)
    }

    @Test func removingAGroupTakesItsItems() {
        let group = Draft.Group(match: .any, items: [condition(.media(.video)), condition(.media(.audio))])
        let removed = Rules.removing(draft([.group(group)]), item: group.id)
        #expect(removed.root.items.isEmpty)
        #expect(Rules.issues(removed).contains(.noConditions))
    }

    @Test func aNewGroupHoldsOneVideoCondition() {
        let added = Rules.addingGroup(draft([condition(.watch(.watched))]))
        guard case .group(let group)? = added.root.items.last else { Issue.record("no group"); return }
        #expect(group.items.count == 1 && group.match == .all)
        guard case .condition(let only) = group.items[0] else { Issue.record("no condition"); return }
        #expect(only.kind == .media(.video))
        #expect(Rules.nodeCount(added) == 4)
    }

    @Test func aConditionIsAddedToTheGroupItWasAskedFor() {
        let group = Draft.Group(match: .any, items: [condition(.media(.video))])
        let added = Rules.addingCondition(draft([.group(group)]), toGroup: group.id)
        guard case .group(let after)? = added.root.items.first else { Issue.record("no group"); return }
        #expect(after.items.count == 2)
        #expect(added.root.items.count == 1)
    }

    @Test func theMatchOfOneGroupChangesAlone() {
        let group = Draft.Group(match: .all, items: [condition(.media(.video))])
        let start = draft([.group(group)])
        let changed = Rules.setting(start, match: .any, ofGroup: group.id)
        #expect(changed.root.match == .all)
        guard case .group(let inner)? = changed.root.items.first else { Issue.record("no group"); return }
        #expect(inner.match == .any)
        #expect(Rules.setting(start, match: .any, ofGroup: start.root.id).root.match == .any)
    }

    @Test func aNumberBoxTakesDigitsOnlyAndKeepsTheOldValueForAnythingElse() {
        #expect(Rules.acceptedNumber(old: "30", new: "301") == "301")
        #expect(Rules.acceptedNumber(old: "30", new: "") == "")
        #expect(Rules.acceptedNumber(old: "30", new: "3a") == "30")
        #expect(Rules.acceptedNumber(old: "30", new: "٣٠") == "30")
        #expect(Rules.acceptedNumber(old: "30", new: "1 2") == "30")
        #expect(Rules.acceptedNumber(old: "30", new: "-5") == "30")
        #expect(Rules.acceptedNumber(old: "30", new: "12345678") == "30")
    }

    @Test func theArrowKeysStepByOneAndNeverBelowOne() {
        #expect(Rules.stepped("30", by: 1) == "31")
        #expect(Rules.stepped("30", by: -1) == "29")
        #expect(Rules.stepped("1", by: -1) == "1")
        #expect(Rules.stepped("", by: 1) == "2")
        #expect(Rules.stepped("x", by: -1) == "1")
    }

    // MARK: Spoken

    @Test func everyConditionHasASpokenSentence() {
        func spoken(_ kind: Draft.Condition.Kind) -> String { Rules.spoken(.init(kind: kind)) }
        #expect(spoken(.duration(shorter: true, value: "30", unit: .minutes)) == FL("时长短于 \("30") 分钟"))
        #expect(spoken(.duration(shorter: true, value: "2", unit: .hours)) == FL("时长短于 \("2") 小时"))
        #expect(spoken(.duration(shorter: false, value: "30", unit: .minutes)) == FL("时长不短于 \("30") 分钟"))
        #expect(spoken(.duration(shorter: false, value: "2", unit: .hours)) == FL("时长不短于 \("2") 小时"))
        #expect(spoken(.added(days: "7")) == FL("最近 \("7") 天内添加"))
        #expect(spoken(.played(days: "30")) == FL("最近 \("30") 天内播放过"))
        #expect(spoken(.media(.video)) == FL("类型为视频"))
        #expect(spoken(.media(.audio)) == FL("类型为音频"))
        #expect(spoken(.watch(.unwatched)) == FL("观看状态为未看完"))
        #expect(spoken(.watch(.watched)) == FL("观看状态为已看完"))
        #expect(spoken(.watch(.neverPlayed)) == FL("观看状态为从未播放"))
        #expect(spoken(.watch(.inProgress)) == FL("观看状态为正在观看"))
    }

    @Test func theRowAndGroupLabelsWrapTheSpokenSentence() {
        let row = Draft.Condition(kind: .duration(shorter: true, value: "30", unit: .minutes))
        #expect(Rules.label(row) == FL("条件：\(Rules.spoken(row))"))
        let group = Draft.Group(match: .any, items: [condition(.media(.video)), condition(.media(.audio))])
        #expect(Rules.label(group) == FL("条件组：\(Rules.title(.any))，\(2) 项"))
    }

    // MARK: Failures

    @Test func everyBackEndErrorHasAPlaceAndASentence() {
        let all: [SmartPlaylistError] = [.invalidName, .invalidRule, .invalidScope, .invalidPage, .staleCursor, .scopeChanged, .privacyRestricted,
                                         .duplicateName, .capacity, .notFound, .revisionConflict, .corruptDefinition, .databaseUnavailable, .cancelled]
        for error in all {
            let failure = Rules.failure(for: error)
            #expect(!failure.text.isEmpty, "\(error)")
        }
        #expect(Rules.failure(for: .duplicateName).place == .name)
        #expect(Rules.failure(for: .invalidName).place == .name)
        #expect(Rules.failure(for: .capacity).place == .top)
        #expect(Rules.failure(for: .scopeChanged).place == .closesForm)
        #expect(Rules.failure(for: .revisionConflict).canReload)
        #expect(all.filter { Rules.failure(for: $0).canReload } == [.revisionConflict])
    }

    @Test func theCapacitySentenceNamesTheLimitOfTheBackEnd() {
        #expect(Rules.failure(for: .capacity).text == FL("每个范围最多保存 128 个智能列表。请先删除不用的列表。"))
        #expect(SmartPlaylistService.maxDefinitions == 128)
        #expect(Rules.maximumNodes == 32 && Rules.maximumNameLength == 100)
    }

    // MARK: The controller of the form

    private func controller(draft start: Draft? = nil, original: SmartPlaylistSummary? = nil,
                            save: @escaping (String, SmartPlaylistRule, SmartPlaylistSummary?) throws -> SmartPlaylistSummary = { name, _, previous in
                                SmartPlaylistSummary(id: previous?.id ?? UUID(), name: name, revision: (previous?.revision ?? 0) + 1) },
                            load: @escaping (UUID) throws -> SmartPlaylistDefinition = { _ in throw SmartPlaylistError.notFound },
                            finish: @escaping (SmartPlaylistRuleEditorController.Outcome) -> Void = { _ in }) -> SmartPlaylistRuleEditorController {
        SmartPlaylistRuleEditorController(draft: start ?? Rules.newDraft(), original: original, save: save, load: load, finish: finish)
    }

    @Test func aNewFormCannotBeSavedUntilItHasAName() {
        var finished: [SmartPlaylistRuleEditorController.Outcome] = []
        let controller = controller(finish: { finished.append($0) })
        #expect(!controller.data.canSave)
        controller.save()
        #expect(finished.isEmpty)
        var named = controller.data.draft
        named.name = "没看完的短片"  // l10n-ignore
        controller.edit(named)
        #expect(controller.data.canSave)
        controller.save()
        #expect(finished.count == 1)
        if case .saved(let summary)? = finished.first { #expect(summary.name == "没看完的短片") } else { Issue.record("not saved") }  // l10n-ignore
    }

    @Test func aSaveOfAnEditedListPassesTheOriginalSummaryAndTheRule() {
        let original = SmartPlaylistSummary(id: UUID(), name: "旧名", revision: 4)  // l10n-ignore
        var seen: [(String, SmartPlaylistRule, SmartPlaylistSummary?)] = []
        let start = Rules.draft(from: SmartPlaylistDefinition(summary: original, rule: .all([.kind(.audio)])))
        let controller = controller(draft: start, original: original, save: { name, rule, previous in
            seen.append((name, rule, previous)); return SmartPlaylistSummary(id: original.id, name: name, revision: 5)
        })
        controller.save()
        #expect(seen.count == 1)
        #expect(seen[0].0 == "旧名" && seen[0].1 == .all([.kind(.audio)]) && seen[0].2 == original)  // l10n-ignore
        #expect(!controller.data.isNew)
    }

    @Test func aTakenNameShowsUnderTheNameAndIsClearedByTypingAnother() {
        let controller = controller(save: { _, _, _ in throw SmartPlaylistError.duplicateName })
        var named = controller.data.draft
        named.name = "没看完的短片"  // l10n-ignore
        controller.edit(named)
        controller.save()
        #expect(controller.data.nameError == FL("这个范围里已有同名的智能列表。"))
        #expect(!controller.data.canSave)
        named.name = "没看完的短片 2"  // l10n-ignore
        controller.edit(named)
        #expect(controller.data.nameError == nil)
        #expect(controller.data.canSave)
    }

    @Test func aConflictShowsTheNoticeWithReloadAndReloadingReplacesTheDraft() {
        let stored = SmartPlaylistSummary(id: UUID(), name: "新名", revision: 9)  // l10n-ignore
        let original = SmartPlaylistSummary(id: stored.id, name: "旧名", revision: 8)  // l10n-ignore
        let controller = controller(draft: Rules.draft(from: SmartPlaylistDefinition(summary: original, rule: .all([.kind(.video)]))), original: original,
                                    save: { _, _, _ in throw SmartPlaylistError.revisionConflict },
                                    load: { _ in SmartPlaylistDefinition(summary: stored, rule: .any([.watch(.watched)])) })
        controller.save()
        #expect(controller.data.saveError == FL("这个智能列表刚刚被修改过。请重新载入后再改。"))
        #expect(controller.data.canReload)
        // An edit does not hide the conflict.
        var edited = controller.data.draft
        edited.name = "我的改动"  // l10n-ignore
        controller.edit(edited)
        #expect(controller.data.canReload)
        controller.reload()
        #expect(controller.data.draft.name == "新名")  // l10n-ignore
        #expect(controller.data.draft.root.match == .any)
        #expect(controller.data.saveError == nil && !controller.data.canReload)
    }

    @Test func aScopeThatWentAwayClosesTheFormAndOtherFailuresStayInIt() {
        var outcomes: [SmartPlaylistRuleEditorController.Outcome] = []
        let gone = controller(save: { _, _, _ in throw SmartPlaylistError.scopeChanged }, finish: { outcomes.append($0) })
        var named = gone.data.draft
        named.name = "x"
        gone.edit(named); gone.save()
        #expect(outcomes == [.scopeChanged])

        outcomes = []
        let full = controller(save: { _, _, _ in throw SmartPlaylistError.capacity }, finish: { outcomes.append($0) })
        full.edit(named); full.save()
        #expect(outcomes.isEmpty)
        #expect(full.data.saveError == FL("每个范围最多保存 128 个智能列表。请先删除不用的列表。"))
        #expect(!full.data.isSaving)
    }

    @Test func cancellingEndsTheFormWithoutSaving() {
        var outcomes: [SmartPlaylistRuleEditorController.Outcome] = []
        let controller = controller(save: { _, _, _ in Issue.record("saved"); throw SmartPlaylistError.cancelled }, finish: { outcomes.append($0) })
        controller.cancel()
        #expect(outcomes == [.cancelled])
    }

    @Test func aFormOnARealServiceSavesAndFindsTheListAgain() throws {
        let rig = try HomeLibraryRig(label: "draft-form")
        defer { rig.finish() }
        let service = try SmartPlaylistService(library: rig.library, scope: .local, current: { SmartPlaylistAccess(scope: .local, privacy: .standard) })
        var saved: SmartPlaylistSummary?
        let form = SmartPlaylistRuleEditorController(service: service, definition: nil, finish: { if case .saved(let summary) = $0 { saved = summary } })
        var named = form.data.draft
        named.name = "没看完的短片"  // l10n-ignore
        named.root.items.append(condition(.duration(shorter: true, value: "30", unit: .minutes)))
        form.edit(named)
        form.save()
        let summary = try #require(saved)
        let stored = try service.definition(summary.id)
        #expect(stored.rule == .all([.watch(.unwatched), .durationLessThan(seconds: 1_800)]))
        // The same name again is a clash the form reports under the name.
        let again = SmartPlaylistRuleEditorController(service: service, definition: nil, finish: { _ in })
        again.edit(named); again.save()
        #expect(again.data.nameError == FL("这个范围里已有同名的智能列表。"))
        // An edit of the stored list with its summary succeeds; with the stale summary it is a conflict.
        let edit = SmartPlaylistRuleEditorController(service: service, definition: stored, finish: { _ in })
        let stale = SmartPlaylistRuleEditorController(service: service, definition: stored, finish: { _ in })
        edit.save()
        stale.save()
        #expect(stale.data.canReload)
        stale.reload()
        #expect(stale.data.saveError == nil)
    }

    // MARK: Fixtures

    @Test func theEditorFixturesShowWhatTheirSurfacesName() {
        #expect(Rules.nodeCount(SmartPlaylistRuleEditorFixture.groupedDraft) == 8)
        #expect(SmartPlaylistRuleEditorFixture.invalid.issues.contains { if case .duration = $0 { true } else { false } })
        #expect(SmartPlaylistRuleEditorFixture.invalid.nameError != nil && !SmartPlaylistRuleEditorFixture.invalid.canSave)
        #expect(SmartPlaylistRuleEditorFixture.conflict.canReload)
        #expect(SmartPlaylistRuleEditorFixture.new.isNew && SmartPlaylistRuleEditorFixture.new.issues == [.nameEmpty])
        #expect(!SmartPlaylistRuleEditorFixture.editGroup.isNew && SmartPlaylistRuleEditorFixture.editGroup.issues.isEmpty)
    }
}
