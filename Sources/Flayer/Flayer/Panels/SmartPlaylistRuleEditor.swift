import AppKit
import SwiftUI

extension FlayerMetrics {
    static let smartPlaylistEditorSize = CGSize(width: 600, height: 560)
    static let smartPlaylistEditorMinimumWidth = smartPlaylistEditorSize.width * 0.8
    static let smartPlaylistNumberFieldWidth: CGFloat = 64
    static let smartPlaylistGroupIndent: CGFloat = 20
}

// MARK: - The draft

/// The form's copy of a smart playlist: a name and a tree of conditions, with the numbers as the text the person typed (so an empty or
/// out-of-range box is a state of the draft, not an error of the program).
struct SmartPlaylistDraft: Equatable {
    enum Match: Equatable { case all, any }
    enum Unit: Equatable { case minutes, hours }

    struct Condition: Equatable, Identifiable {
        enum Kind: Equatable {
            case watch(SmartPlaylistWatch)
            case duration(shorter: Bool, value: String, unit: Unit)
            case added(days: String)
            case played(days: String)
            case media(SmartPlaylistKind)
        }
        var id = UUID()
        var kind: Kind
    }

    enum Item: Equatable, Identifiable {
        case condition(Condition)
        case group(Group)

        var id: UUID {
            switch self {
            case .condition(let condition): condition.id
            case .group(let group): group.id
            }
        }
    }

    struct Group: Equatable, Identifiable {
        var id = UUID()
        var match: Match
        var items: [Item]
    }

    var name: String
    var root: Group
}

/// What is wrong with a draft (the form shows each next to what it concerns).
enum SmartPlaylistDraftIssue: Equatable {
    /// The name is empty after trimming (nothing is shown: a person who has not typed yet is not scolded).
    case nameEmpty
    case nameInvalid
    case noConditions
    case emptyGroup(UUID)
    case duration(UUID)
    case days(UUID)
    case tooManyNodes
}

// MARK: - Rules

enum SmartPlaylistDraftRules {
    static let maximumNodes = SmartPlaylistRule.maxNodes
    static let maximumNameLength = 100
    static let minuteRange = 1...525_600
    static let hourRange = 1...8_760
    static let dayRange = 1...3_650

    /// The kinds of condition a row offers.
    enum Field: CaseIterable, Equatable {
        case watch, duration, added, played, media

        var title: String {
            switch self {
            case .watch: FL("观看状态")
            case .duration: FL("时长")
            case .added: FL("添加时间")
            case .played: FL("上次播放")
            case .media: FL("类型")
            }
        }
    }

    static func field(of condition: SmartPlaylistDraft.Condition) -> Field {
        switch condition.kind {
        case .watch: .watch
        case .duration: .duration
        case .added: .added
        case .played: .played
        case .media: .media
        }
    }

    // MARK: Titles

    static func title(_ match: SmartPlaylistDraft.Match) -> String {
        match == .all ? FL("满足以下全部条件") : FL("满足以下任一条件")
    }

    static func title(_ watch: SmartPlaylistWatch) -> String {
        switch watch {
        case .unwatched: FL("未看完")
        case .watched: FL("已看完")
        case .neverPlayed: FL("从未播放")
        case .inProgress: FL("正在观看")
        }
    }

    static func title(_ kind: SmartPlaylistKind) -> String { kind == .video ? FL("视频") : FL("音频") }

    static func title(_ unit: SmartPlaylistDraft.Unit) -> String { unit == .minutes ? FL("分钟") : FL("小时") }

    static func title(shorter: Bool) -> String { shorter ? FL("短于") : FL("不短于") }

    // MARK: New and converted drafts

    /// The condition a new row starts as for a field.
    static func defaultKind(for field: Field, keeping old: SmartPlaylistDraft.Condition.Kind? = nil) -> SmartPlaylistDraft.Condition.Kind {
        switch field {
        case .watch: return .watch(.unwatched)
        case .duration: return .duration(shorter: true, value: "30", unit: .minutes)
        case .added:
            if case .played(let days)? = old { return .added(days: days) }
            return .added(days: "7")
        case .played:
            if case .added(let days)? = old { return .played(days: days) }
            return .played(days: "7")
        case .media: return .media(.video)
        }
    }

    /// An empty draft for a new list: one condition (not finished watching), so that a name is all it needs.
    static func newDraft() -> SmartPlaylistDraft {
        SmartPlaylistDraft(name: "", root: .init(match: .all, items: [.condition(.init(kind: .watch(.unwatched)))]))
    }

    /// The new group's first condition (a group is never empty).
    static func newGroup() -> SmartPlaylistDraft.Group {
        .init(match: .all, items: [.condition(.init(kind: .media(.video)))])
    }

    /// 90 seconds are 2 minutes, a whole number of hours is shown in hours, the rest in minutes rounded up.
    static func durationDisplay(seconds: Int) -> (value: Int, unit: SmartPlaylistDraft.Unit) {
        if seconds >= 3_600, seconds % 3_600 == 0 { return (seconds / 3_600, .hours) }
        return (max(1, (seconds + 59) / 60), .minutes)
    }

    static func draft(from definition: SmartPlaylistDefinition) -> SmartPlaylistDraft {
        SmartPlaylistDraft(name: definition.summary.name, root: root(of: definition.rule))
    }

    private static func root(of rule: SmartPlaylistRule) -> SmartPlaylistDraft.Group {
        switch item(of: rule) {
        case .group(let group): group
        case .condition(let condition): .init(match: .all, items: [.condition(condition)])
        }
    }

    private static func item(of rule: SmartPlaylistRule) -> SmartPlaylistDraft.Item {
        switch rule {
        case .all(let children): .group(.init(match: .all, items: children.map(item(of:))))
        case .any(let children): .group(.init(match: .any, items: children.map(item(of:))))
        case .durationLessThan(let seconds): .condition(.init(kind: durationKind(seconds, shorter: true)))
        case .durationAtLeast(let seconds): .condition(.init(kind: durationKind(seconds, shorter: false)))
        case .addedWithin(let days): .condition(.init(kind: .added(days: String(days))))
        case .playedWithin(let days): .condition(.init(kind: .played(days: String(days))))
        case .kind(let kind): .condition(.init(kind: .media(kind)))
        case .watch(let watch): .condition(.init(kind: .watch(watch)))
        }
    }

    private static func durationKind(_ seconds: Int, shorter: Bool) -> SmartPlaylistDraft.Condition.Kind {
        let shown = durationDisplay(seconds: seconds)
        return .duration(shorter: shorter, value: String(shown.value), unit: shown.unit)
    }

    // MARK: To a rule

    /// Everything that is wrong with a draft, as the failure of `rule(from:)`.
    struct DraftIssues: Error, Equatable { let all: [SmartPlaylistDraftIssue] }

    /// The rule the draft stands for, or everything that is wrong with the draft.
    static func rule(from draft: SmartPlaylistDraft) -> Result<SmartPlaylistRule, DraftIssues> {
        let found = issues(draft)
        guard found.isEmpty else { return .failure(DraftIssues(all: found)) }
        return .success(rule(of: draft.root))
    }

    private static func rule(of group: SmartPlaylistDraft.Group) -> SmartPlaylistRule {
        let children = group.items.map { item -> SmartPlaylistRule in
            switch item {
            case .condition(let condition): rule(of: condition)
            case .group(let inner): rule(of: inner)
            }
        }
        return group.match == .all ? .all(children) : .any(children)
    }

    private static func rule(of condition: SmartPlaylistDraft.Condition) -> SmartPlaylistRule {
        switch condition.kind {
        case .watch(let watch): return .watch(watch)
        case .media(let kind): return .kind(kind)
        case .added(let days): return .addedWithin(days: Int(days) ?? 0)
        case .played(let days): return .playedWithin(days: Int(days) ?? 0)
        case .duration(let shorter, let value, let unit):
            let seconds = (Int(value) ?? 0) * (unit == .minutes ? 60 : 3_600)
            return shorter ? .durationLessThan(seconds: seconds) : .durationAtLeast(seconds: seconds)
        }
    }

    // MARK: Counting and checking

    /// The nodes the way the back end counts them: the root group, every group in it and every condition.
    static func nodeCount(_ draft: SmartPlaylistDraft) -> Int { count(draft.root) }

    private static func count(_ group: SmartPlaylistDraft.Group) -> Int {
        1 + group.items.reduce(0) { sum, item in
            switch item {
            case .condition: sum + 1
            case .group(let inner): sum + count(inner)
            }
        }
    }

    /// Whether the name is one the back end takes: no control character, at most 512 bytes before and 100 characters (320 bytes) after
    /// trimming, not empty.
    static func nameIssue(_ name: String) -> SmartPlaylistDraftIssue? {
        guard name.utf8.count <= 512, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return .nameInvalid }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        if trimmed.isEmpty { return .nameEmpty }
        guard trimmed.count <= maximumNameLength, trimmed.utf8.count <= 320 else { return .nameInvalid }
        return nil
    }

    /// The number a box holds, when it is a whole number of digits.
    static func number(_ text: String) -> Int? {
        let digits = text.trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.count <= 7, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    static func issues(_ draft: SmartPlaylistDraft) -> [SmartPlaylistDraftIssue] {
        var found: [SmartPlaylistDraftIssue] = []
        if let name = nameIssue(draft.name) { found.append(name) }
        if draft.root.items.isEmpty { found.append(.noConditions) }
        collect(draft.root, isRoot: true, into: &found)
        if nodeCount(draft) > maximumNodes { found.append(.tooManyNodes) }
        return found
    }

    private static func collect(_ group: SmartPlaylistDraft.Group, isRoot: Bool, into found: inout [SmartPlaylistDraftIssue]) {
        if group.items.isEmpty, !isRoot { found.append(.emptyGroup(group.id)) }
        for item in group.items {
            switch item {
            case .group(let inner): collect(inner, isRoot: false, into: &found)
            case .condition(let condition):
                switch condition.kind {
                case .duration(_, let value, let unit):
                    if !(number(value).map { (unit == .minutes ? minuteRange : hourRange).contains($0) } ?? false) { found.append(.duration(condition.id)) }
                case .added(let days), .played(let days):
                    if !(number(days).map { dayRange.contains($0) } ?? false) { found.append(.days(condition.id)) }
                case .watch, .media: break
                }
            }
        }
    }

    /// The sentence under a field or a row for an issue; nil for the issues that show nothing next to them.
    static func text(for issue: SmartPlaylistDraftIssue) -> String? {
        switch issue {
        case .nameEmpty: nil
        case .nameInvalid: FL("名称最多 100 个字，不能包含换行等控制字符。")
        case .noConditions, .emptyGroup: FL("至少添加一项条件。")
        case .duration: FL("时长请填 1 到 525600 分钟（或 1 到 8760 小时）。")
        case .days: FL("天数请填 1 到 3650。")
        case .tooManyNodes: FL("已达到 32 项的上限。")
        }
    }

    /// The first issue that concerns the condition or group `id` (its row shows it).
    static func issue(for id: UUID, in issues: [SmartPlaylistDraftIssue]) -> SmartPlaylistDraftIssue? {
        issues.first { found in
            switch found {
            case .duration(let other), .days(let other), .emptyGroup(let other): other == id
            default: false
            }
        }
    }

    // MARK: Editing the tree (pure: each returns the changed draft)

    static func updating(_ draft: SmartPlaylistDraft, condition id: UUID, _ change: (inout SmartPlaylistDraft.Condition) -> Void) -> SmartPlaylistDraft {
        var copy = draft
        copy.root = updating(draft.root, condition: id, change)
        return copy
    }

    private static func updating(_ group: SmartPlaylistDraft.Group, condition id: UUID,
                                 _ change: (inout SmartPlaylistDraft.Condition) -> Void) -> SmartPlaylistDraft.Group {
        var copy = group
        copy.items = group.items.map { item in
            switch item {
            case .condition(var condition):
                if condition.id == id { change(&condition) }
                return .condition(condition)
            case .group(let inner): return .group(updating(inner, condition: id, change))
            }
        }
        return copy
    }

    static func setting(_ draft: SmartPlaylistDraft, match: SmartPlaylistDraft.Match, ofGroup id: UUID) -> SmartPlaylistDraft {
        var copy = draft
        copy.root = mapGroup(draft.root, id) { $0.match = match }
        return copy
    }

    /// Adds a condition at the end of the group `id` (the root when nil).
    static func addingCondition(_ draft: SmartPlaylistDraft, toGroup id: UUID? = nil) -> SmartPlaylistDraft {
        guard nodeCount(draft) < maximumNodes else { return draft }
        var copy = draft
        copy.root = mapGroup(draft.root, id ?? draft.root.id) { $0.items.append(.condition(.init(kind: .watch(.unwatched)))) }
        return copy
    }

    /// Adds a group (with its one condition, two nodes) at the end of the root group.
    static func addingGroup(_ draft: SmartPlaylistDraft) -> SmartPlaylistDraft {
        guard nodeCount(draft) + 2 <= maximumNodes else { return draft }
        var copy = draft
        copy.root.items.append(.group(newGroup()))
        return copy
    }

    /// Whether the two add buttons still have room.
    static func canAddCondition(_ draft: SmartPlaylistDraft) -> Bool { nodeCount(draft) < maximumNodes }
    static func canAddGroup(_ draft: SmartPlaylistDraft) -> Bool { nodeCount(draft) + 2 <= maximumNodes }

    /// Removes a condition or a group; a group whose last item goes goes with it. The root group stays (it may be empty: saving is
    /// disabled then).
    static func removing(_ draft: SmartPlaylistDraft, item id: UUID) -> SmartPlaylistDraft {
        var copy = draft
        copy.root = removing(draft.root, id)
        return copy
    }

    private static func removing(_ group: SmartPlaylistDraft.Group, _ id: UUID) -> SmartPlaylistDraft.Group {
        var copy = group
        copy.items = group.items.compactMap { item in
            switch item {
            case .condition(let condition): return condition.id == id ? nil : item
            case .group(let inner):
                if inner.id == id { return nil }
                let reduced = removing(inner, id)
                return reduced.items.isEmpty ? nil : .group(reduced)
            }
        }
        return copy
    }

    private static func mapGroup(_ group: SmartPlaylistDraft.Group, _ id: UUID, _ change: (inout SmartPlaylistDraft.Group) -> Void) -> SmartPlaylistDraft.Group {
        var copy = group
        if group.id == id { change(&copy) }
        copy.items = copy.items.map { item in
            if case .group(let inner) = item { return .group(mapGroup(inner, id, change)) }
            return item
        }
        return copy
    }

    /// What a number box holds after the person typed `new` over `old`: digits only; a paste with anything else keeps the old value.
    static func acceptedNumber(old: String, new: String) -> String {
        new.allSatisfy { $0.isASCII && $0.isNumber } && new.count <= 7 ? new : old
    }

    /// `text` plus `delta` (at least 1), for the arrow keys; an empty or unreadable box starts from 1.
    static func stepped(_ text: String, by delta: Int) -> String { String(max(1, (number(text) ?? 1) + delta)) }

    // MARK: Spoken

    /// The sentence a screen reader says for a condition ("时长短于 30 分钟").
    static func spoken(_ condition: SmartPlaylistDraft.Condition) -> String {
        switch condition.kind {
        case .watch(let watch):
            switch watch {
            case .unwatched: return FL("观看状态为未看完")
            case .watched: return FL("观看状态为已看完")
            case .neverPlayed: return FL("观看状态为从未播放")
            case .inProgress: return FL("观看状态为正在观看")
            }
        case .media(let kind): return kind == .video ? FL("类型为视频") : FL("类型为音频")
        case .added(let days): return FL("最近 \(days) 天内添加")
        case .played(let days): return FL("最近 \(days) 天内播放过")
        case .duration(let shorter, let value, let unit):
            switch (shorter, unit) {
            case (true, .minutes): return FL("时长短于 \(value) 分钟")
            case (true, .hours): return FL("时长短于 \(value) 小时")
            case (false, .minutes): return FL("时长不短于 \(value) 分钟")
            case (false, .hours): return FL("时长不短于 \(value) 小时")
            }
        }
    }

    static func label(_ condition: SmartPlaylistDraft.Condition) -> String { FL("条件：\(spoken(condition))") }

    static func label(_ group: SmartPlaylistDraft.Group) -> String { FL("条件组：\(title(group.match))，\(group.items.count) 项") }

    /// "共 8 项，最多 32 项", or the limit sentence at 32.
    static func countText(_ draft: SmartPlaylistDraft) -> String {
        let count = nodeCount(draft)
        return count >= maximumNodes ? FL("已达到 32 项的上限。") : FL("共 \(count) 项，最多 32 项")
    }

    // MARK: Failures of the save

    struct SaveFailure: Equatable {
        enum Place: Equatable { case name, top, closesForm }
        var place: Place
        var text: String
        var canReload = false
    }

    /// Where and how a back-end error of a save shows (the form's table of failures).
    static func failure(for error: SmartPlaylistError) -> SaveFailure {
        switch error {
        case .invalidName: SaveFailure(place: .name, text: FL("名称最多 100 个字，不能包含换行等控制字符。"))
        case .duplicateName: SaveFailure(place: .name, text: FL("这个范围里已有同名的智能列表。"))
        case .capacity: SaveFailure(place: .top, text: FL("每个范围最多保存 128 个智能列表。请先删除不用的列表。"))
        case .revisionConflict: SaveFailure(place: .top, text: FL("这个智能列表刚刚被修改过。请重新载入后再改。"), canReload: true)
        case .privacyRestricted: SaveFailure(place: .top, text: FL("播放历史已关闭，不能新建或修改智能列表。"))
        case .notFound: SaveFailure(place: .top, text: FL("这个智能列表已被删除。"))
        case .databaseUnavailable: SaveFailure(place: .top, text: FL("暂时无法读取媒体库。"))
        case .scopeChanged: SaveFailure(place: .closesForm, text: FL("这个网盘账号已断开，已切换到本机文件。"))
        case .invalidRule, .invalidScope, .invalidPage, .staleCursor, .corruptDefinition, .cancelled:
            SaveFailure(place: .top, text: FL("条件不完整或超出范围，请检查每一项。"))
        }
    }
}

// MARK: - Data and actions

struct SmartPlaylistRuleEditorData: Equatable {
    var draft: SmartPlaylistDraft
    var isNew: Bool
    var issues: [SmartPlaylistDraftIssue] = []
    /// A sentence the back end gave for the name (it is already taken), shown under the name box.
    var nameError: String?
    /// A failed save, at the top of the form.
    var saveError: String?
    var canReload = false
    var isSaving = false

    var canSave: Bool { issues.isEmpty && !isSaving && nameError == nil }
}

struct SmartPlaylistRuleEditorActions {
    var edit: (SmartPlaylistDraft) -> Void = { _ in }
    var save: () -> Void = {}
    var cancel: () -> Void = {}
    var reload: () -> Void = {}
}

// MARK: - The form

enum SmartPlaylistEditorFocus: Equatable, Hashable {
    case name
    case field(UUID)

    static func initial(for draft: SmartPlaylistDraft, isNew: Bool) -> Self {
        func firstCondition(in group: SmartPlaylistDraft.Group) -> UUID? {
            for item in group.items {
                switch item {
                case .condition(let condition): return condition.id
                case .group(let inner):
                    if let id = firstCondition(in: inner) { return id }
                }
            }
            return nil
        }
        guard !isNew, let id = firstCondition(in: draft.root) else { return .name }
        return .field(id)
    }
}

struct SmartPlaylistRuleEditor: View {
    typealias Rules = SmartPlaylistDraftRules
    let data: SmartPlaylistRuleEditorData
    var actions = SmartPlaylistRuleEditorActions()
    /// The offscreen renderer observes real focus, not a simulated ring. The live sheet has no observer.
    var observeFieldFocus: ((SmartPlaylistEditorFocus?) -> Void)? = nil
    @FocusState private var editingFocus: SmartPlaylistEditorFocus?

    private var draft: SmartPlaylistDraft { data.draft }
    private var initialFocus: SmartPlaylistEditorFocus { .initial(for: draft, isNew: data.isNew) }

    var body: some View {
        UtilityPanelPage(title: data.isNew ? FL("新建智能列表") : FL("编辑智能列表"), form: { form }, footer: { footer })
            .defaultFocus($editingFocus, initialFocus == .name ? nil : initialFocus, priority: .userInitiated)
            .onChange(of: editingFocus, initial: true) { _, value in observeFieldFocus?(value) }
            .accessibilityElement(children: .contain)
    }

    private var footer: some View {
        LocalToolRunBar(status: nil, isBusy: false,
                        primary: .init(title: FL("保存"), enabled: data.canSave, isDefault: false, action: actions.save),
                        secondary: .init(title: FL("取消"), isDefault: false, isCancel: true, action: actions.cancel))
    }

    @ViewBuilder private var form: some View {
        if let error = data.saveError {
            if data.canReload {
                // A grouped Form draws a second card for a row, even with a clear row background.
                Section {} footer: {
                    FlayerInlineNotice(text: error, actions: [FlayerNoticeAction(title: FL("重新载入"), action: actions.reload)])
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, -FlayerSpace.control)
                }
            } else {
                Section { FlayerInlineNotice(text: error) }
            }
        }
        Section {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                HStack(alignment: .center, spacing: FlayerSpace.md) {
                    Text(FL("名称"))
                    FlayerField(placeholder: FL("例如：没看完的短片"), text: nameBinding, autofocus: initialFocus == .name,
                                minHeight: FlayerMetrics.compactFieldHeight, isInvalid: nameText != nil, onSubmit: submitName)
                        // The grouped form otherwise draws the field's title as a second label beside its explicit prompt.
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(FL("名称"))
                }
                if let nameText { warning(nameText) }
            }
        }
        Section(FL("条件")) {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                GroupBody(group: draft.root, isRoot: true, depth: 0, data: data, actions: actions, editorFocus: $editingFocus)
                HStack(spacing: FlayerSpace.sm) {
                    SettingsButton(FL("添加条件")) { actions.edit(Rules.addingCondition(draft)) }
                        .disabled(!Rules.canAddCondition(draft))
                    SettingsButton(FL("添加条件组")) { actions.edit(Rules.addingGroup(draft)) }
                        .disabled(!Rules.canAddGroup(draft))
                }
                if data.issues.contains(.noConditions), let text = Rules.text(for: .noConditions) { warning(text) }
                Text(Rules.countText(draft)).flayerFont(.caption)
                    .foregroundStyle(Rules.nodeCount(draft) >= Rules.maximumNodes ? AnyShapeStyle(FlayerPalette.warning) : AnyShapeStyle(FlayerPalette.textSecondary))
            }
        }
    }

    /// The sentence under the name box: the back end's, or the check of the name.
    private var nameText: String? {
        if let nameError = data.nameError { return nameError }
        return data.issues.compactMap { $0 == .nameInvalid ? Rules.text(for: $0) : nil }.first
    }

    private var nameBinding: Binding<String> {
        Binding(get: { draft.name }, set: { value in
            var copy = draft
            copy.name = value
            actions.edit(copy)
        })
    }

    private func submitName() { if data.canSave { actions.save() } }

    private func warning(_ text: String) -> some View {
        Text(text).flayerFont(.caption).foregroundStyle(FlayerPalette.warning).fixedSize(horizontal: false, vertical: true)
    }
}

/// One group of conditions with its rows (the root group has no bar and no remove button; a nested one has both). A group inside a group
/// is drawn the same way, one more step in.
private struct GroupBody: View {
    typealias Rules = SmartPlaylistDraftRules
    let group: SmartPlaylistDraft.Group
    let isRoot: Bool
    let depth: Int
    let data: SmartPlaylistRuleEditorData
    let actions: SmartPlaylistRuleEditorActions
    let editorFocus: FocusState<SmartPlaylistEditorFocus?>.Binding
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var draft: SmartPlaylistDraft { data.draft }

    var body: some View {
        if isRoot {
            content
        } else {
            HStack(alignment: .top, spacing: 0) {
                Rectangle().fill(FlayerPalette.hairlineStrong).frame(width: FlayerMetrics.selectionOutlineWidth)
                    .accessibilityHidden(true)
                content.padding(.leading, FlayerSpace.sm)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Rules.label(group))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            HStack(spacing: FlayerSpace.sm) {
                RulePopup(values: [.all, .any], selection: matchBinding, singleLine: true) { Rules.title($0) }
                Spacer(minLength: 0)
                if !isRoot {
                    FlayerIconButton(symbol: "minus.circle", label: FL("移除这个条件组"), size: 26) { actions.edit(Rules.removing(draft, item: group.id)) }
                }
            }
            ForEach(group.items) { item in
                Group {
                    switch item {
                    case .condition(let condition):
                        SmartPlaylistConditionRow(condition: condition, data: data, actions: actions, editorFocus: editorFocus)
                    case .group(let inner):
                        GroupBody(group: inner, isRoot: false, depth: depth + 1, data: data, actions: actions, editorFocus: editorFocus)
                            .padding(.leading, depth == 0 && !isRoot ? 0 : FlayerMetrics.smartPlaylistGroupIndent)
                    }
                }
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            if !isRoot, Rules.canAddCondition(draft) {
                SettingsButton(FL("添加条件")) { actions.edit(Rules.addingCondition(draft, toGroup: group.id)) }
            }
            if let issue = Rules.issue(for: group.id, in: data.issues), let text = Rules.text(for: issue) {
                Text(text).flayerFont(.caption).foregroundStyle(FlayerPalette.warning)
            }
        }
        .padding(.leading, isRoot ? 0 : FlayerMetrics.smartPlaylistGroupIndent - FlayerSpace.sm)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: group.items.map(\.id))
    }

    private var matchBinding: Binding<SmartPlaylistDraft.Match> {
        Binding(get: { group.match }, set: { actions.edit(Rules.setting(draft, match: $0, ofGroup: group.id)) })
    }
}

/// Keep the system menu, keyboard navigation and selected item. Only its closed label changes:
/// the grouped Form's value-style picker otherwise separates a grey value from its arrow.
private struct RulePopup<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    var singleLine = false
    var editorFocus: FocusState<SmartPlaylistEditorFocus?>.Binding? = nil
    var focusTarget: SmartPlaylistEditorFocus? = nil
    let title: (Value) -> String

    var body: some View {
        if let editorFocus, let focusTarget {
            menu
                .focusable(interactions: .activate)
                .focused(editorFocus, equals: focusTarget)
        } else {
            menu
        }
    }

    private var menu: some View {
        let current = title(selection)
        return Menu {
            Picker(FL("条件"), selection: $selection) {
                ForEach(values, id: \.self) { Text(title($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: FlayerSpace.sm) {
                Text(current).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(singleLine ? 1 : nil).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, FlayerSpace.sm)
            .padding(.vertical, FlayerSpace.xs)
            .frame(minHeight: FlayerMetrics.compactFieldHeight)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(FL("条件：\(current)"))
    }
}

/// One condition: the field, what depends on it, and the remove button.
struct SmartPlaylistConditionRow: View {
    typealias Rules = SmartPlaylistDraftRules
    let condition: SmartPlaylistDraft.Condition
    let data: SmartPlaylistRuleEditorData
    let actions: SmartPlaylistRuleEditorActions
    var editorFocus: FocusState<SmartPlaylistEditorFocus?>.Binding? = nil

    private var draft: SmartPlaylistDraft { data.draft }
    private var issue: SmartPlaylistDraftIssue? { Rules.issue(for: condition.id, in: data.issues) }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            // Place the same three controls in either arrangement: a second hidden field menu would
            // compete for the same programmatic focus when the two layouts are measured.
            SmartPlaylistConditionLayout {
                fieldPicker
                naturalControls
                removeButton
            }
            if let issue, let text = Rules.text(for: issue) {
                Text(text).flayerFont(.caption).foregroundStyle(FlayerPalette.warning).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Rules.label(condition))

    }

    private var removeButton: some View {
        FlayerIconButton(symbol: "minus.circle", label: FL("移除这项条件"), size: 26) { actions.edit(Rules.removing(draft, item: condition.id)) }
    }

    private var fieldPicker: some View {
        RulePopup(values: Array(Rules.Field.allCases), selection: fieldBinding,
                  editorFocus: editorFocus, focusTarget: .field(condition.id)) { $0.title }
            .fixedSize()
    }

    private var fieldBinding: Binding<Rules.Field> {
        Binding(get: { Rules.field(of: condition) }, set: { field in
            guard field != Rules.field(of: condition) else { return }
            actions.edit(Rules.updating(draft, condition: condition.id) { $0.kind = Rules.defaultKind(for: field, keeping: $0.kind) })
        })
    }

    private var naturalControls: some View { controls.fixedSize() }

    @ViewBuilder private var controls: some View {
        switch condition.kind {
        case .watch(let watch):
            popup([.unwatched, .watched, .neverPlayed, .inProgress], selected: watch, title: { Rules.title($0) }) { value in
                change { $0.kind = .watch(value) }
            }
        case .media(let kind):
            popup([.video, .audio], selected: kind, title: { Rules.title($0) }) { value in change { $0.kind = .media(value) } }
        case .duration(let shorter, let value, let unit):
            HStack(spacing: FlayerSpace.sm) {
                popup([true, false], selected: shorter, title: { Rules.title(shorter: $0) }) { newValue in
                    change { $0.kind = .duration(shorter: newValue, value: value, unit: unit) }
                }
                numberField(value, label: Rules.Field.duration.title) { text in change { $0.kind = .duration(shorter: shorter, value: text, unit: unit) } }
                popup([.minutes, .hours], selected: unit, title: { Rules.title($0) }) { newUnit in
                    change { $0.kind = .duration(shorter: shorter, value: value, unit: newUnit) }
                }
            }
        case .added(let days):
            HStack(spacing: FlayerSpace.sm) {
                Text(FL("在最近"))
                numberField(days, label: Rules.Field.added.title) { text in change { $0.kind = .added(days: text) } }
                Text(FL("天内"))
            }
        case .played(let days):
            HStack(spacing: FlayerSpace.sm) {
                Text(FL("在最近"))
                numberField(days, label: Rules.Field.played.title) { text in change { $0.kind = .played(days: text) } }
                Text(FL("天内"))
            }
        }
    }

    private func change(_ edit: (inout SmartPlaylistDraft.Condition) -> Void) {
        actions.edit(Rules.updating(draft, condition: condition.id, edit))
    }

    private func popup<Value: Hashable>(_ values: [Value], selected: Value, title: @escaping (Value) -> String,
                                        set: @escaping (Value) -> Void) -> some View {
        RulePopup(values: values, selection: Binding(get: { selected }, set: set), title: title)
    }

    private func numberField(_ text: String, label: String, set: @escaping (String) -> Void) -> some View {
        FlayerField(placeholder: label, text: Binding(get: { text }, set: { set(Rules.acceptedNumber(old: text, new: $0)) }),
                    minHeight: FlayerMetrics.compactFieldHeight, monospacedDigits: true, isInvalid: issue != nil)
            .labelsHidden()
            .frame(width: FlayerMetrics.smartPlaylistNumberFieldWidth)
            .onKeyPress(.upArrow) { set(Rules.stepped(text, by: 1)); return .handled }
            .onKeyPress(.downArrow) { set(Rules.stepped(text, by: -1)); return .handled }
            .accessibilityValue(text)
    }
}

/// Keeps one field focus target while adapting the row at the same natural-width boundary as the two previous forms.
private struct SmartPlaylistConditionLayout: Layout {
    private func plan(_ width: CGFloat?, subviews: Subviews) -> (sizes: [CGSize], width: CGFloat, stacked: Bool, top: CGFloat) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let inlineWidth = sizes.reduce(3 * FlayerSpace.sm) { $0 + $1.width }
        let available = width ?? inlineWidth
        let stacked = inlineWidth > available
        return (sizes, available, stacked, max(sizes[0].height, sizes[2].height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let layout = plan(proposal.width, subviews: subviews)
        let height = layout.stacked ? layout.top + FlayerSpace.sm + layout.sizes[1].height : max(layout.top, layout.sizes[1].height)
        return CGSize(width: layout.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = plan(bounds.width, subviews: subviews)
        let top = layout.stacked ? layout.top : max(layout.top, layout.sizes[1].height)
        func place(_ index: Int, x: CGFloat, y: CGFloat) {
            let size = layout.sizes[index]
            subviews[index].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: size.width, height: size.height))
        }
        place(0, x: 0, y: (top - layout.sizes[0].height) / 2)
        place(2, x: bounds.width - layout.sizes[2].width, y: (top - layout.sizes[2].height) / 2)
        if layout.stacked {
            place(1, x: FlayerMetrics.smartPlaylistGroupIndent, y: top + FlayerSpace.sm)
        } else {
            place(1, x: layout.sizes[0].width + FlayerSpace.sm, y: (top - layout.sizes[1].height) / 2)
        }
    }
}

// MARK: - Fixtures

/// Data for the render surfaces and the tests: no service is built and nothing is read.
enum SmartPlaylistRuleEditorFixture {
    typealias Rules = SmartPlaylistDraftRules

    private static func condition(_ kind: SmartPlaylistDraft.Condition.Kind) -> SmartPlaylistDraft.Item { .condition(.init(kind: kind)) }

    static func data(_ draft: SmartPlaylistDraft, isNew: Bool, nameError: String? = nil, saveError: String? = nil, canReload: Bool = false) -> SmartPlaylistRuleEditorData {
        SmartPlaylistRuleEditorData(draft: draft, isNew: isNew, issues: Rules.issues(draft), nameError: nameError, saveError: saveError, canReload: canReload)
    }

    static let new = data(Rules.newDraft(), isNew: true)

    /// Four conditions and a group of two: eight nodes.
    static let groupedDraft = SmartPlaylistDraft(
        name: "晚上看的短片",  // l10n-ignore
        root: .init(match: .all, items: [
            condition(.watch(.unwatched)),
            condition(.duration(shorter: true, value: "30", unit: .minutes)),
            condition(.added(days: "7")),
            condition(.played(days: "14")),
            .group(.init(match: .any, items: [condition(.media(.video)), condition(.played(days: "30"))])),
        ]))
    static let editGroup = data(groupedDraft, isNew: false)

    /// A name that is taken (the back end's answer) and a duration of 0.
    static var invalid: SmartPlaylistRuleEditorData {
        var draft = Rules.newDraft()
        draft.name = "没看完的短片"  // l10n-ignore
        draft.root.items.append(condition(.duration(shorter: true, value: "0", unit: .minutes)))
        return data(draft, isNew: true, nameError: FL("这个范围里已有同名的智能列表。"))
    }

    static var atLimit: SmartPlaylistRuleEditorData {
        let draft = SmartPlaylistDraft(
            name: "晚上看的短片",  // l10n-ignore
            root: .init(match: .all, items: (1..<Rules.maximumNodes).map { _ in condition(.watch(.unwatched)) }))
        return data(draft, isNew: false)
    }

    static var conflict: SmartPlaylistRuleEditorData {
        data(groupedDraft, isNew: false, saveError: FL("这个智能列表刚刚被修改过。请重新载入后再改。"), canReload: true)
    }
}

// MARK: - Live

/// Holds the draft and talks to the service through three closures (so the form works on any service and a test needs no library).
@MainActor
final class SmartPlaylistRuleEditorController: ObservableObject {
    typealias Rules = SmartPlaylistDraftRules

    enum Outcome: Equatable {
        case saved(SmartPlaylistSummary)
        case cancelled
        /// The account behind the scope went away: the form closes and the window says so.
        case scopeChanged
    }

    @Published private(set) var data: SmartPlaylistRuleEditorData
    private var original: SmartPlaylistSummary?
    private let persist: (String, SmartPlaylistRule, SmartPlaylistSummary?) throws -> SmartPlaylistSummary
    private let loadDefinition: (UUID) throws -> SmartPlaylistDefinition
    private let end: (Outcome) -> Void

    init(draft: SmartPlaylistDraft, original: SmartPlaylistSummary?,
         save: @escaping (String, SmartPlaylistRule, SmartPlaylistSummary?) throws -> SmartPlaylistSummary,
         load: @escaping (UUID) throws -> SmartPlaylistDefinition, finish: @escaping (Outcome) -> Void) {
        self.original = original
        persist = save
        loadDefinition = load
        end = finish
        data = SmartPlaylistRuleEditorData(draft: draft, isNew: original == nil, issues: Rules.issues(draft))
    }

    /// A form for a new list (`definition` nil) or for the stored one, on a service.
    convenience init(service: SmartPlaylistService, definition: SmartPlaylistDefinition?, finish: @escaping (Outcome) -> Void) {
        self.init(draft: definition.map(Rules.draft(from:)) ?? Rules.newDraft(), original: definition?.summary,
                  save: { name, rule, previous in try service.save(name: name, rule: rule, replacing: previous) },
                  load: { try service.definition($0) }, finish: finish)
    }

    func edit(_ draft: SmartPlaylistDraft) {
        let before = data.issues
        if draft.name != data.draft.name { data.nameError = nil }
        data.draft = draft
        data.issues = Rules.issues(draft)
        // A conflict notice stays until the list is reloaded; any other failure goes with the next edit.
        if !data.canReload { data.saveError = nil }
        // A sentence that appears now is announced once (the empty name and the sentences that were there already are not).
        for issue in data.issues where !before.contains(issue) {
            if let text = Rules.text(for: issue) { AccessibilityNotification.Announcement(text).post() }
        }
    }

    func save() {
        guard !data.isSaving else { return }
        switch Rules.rule(from: data.draft) {
        case .failure(let issues):
            data.issues = issues.all
        case .success(let rule):
            data.isSaving = true
            defer { data.isSaving = false }
            do {
                let summary = try persist(data.draft.name, rule, original)
                end(.saved(summary))
            } catch let error as SmartPlaylistError {
                show(error)
            } catch {
                show(.databaseUnavailable)
            }
        }
    }

    private func show(_ error: SmartPlaylistError) {
        let failure = Rules.failure(for: error)
        switch failure.place {
        case .name: data.nameError = failure.text
        case .top: data.saveError = failure.text; data.canReload = failure.canReload
        case .closesForm: end(.scopeChanged)
        }
        AccessibilityNotification.Announcement(failure.text).post()
    }

    /// Replaces the draft by the stored list (a conflict: somebody saved a newer one), dropping this form's changes.
    func reload() {
        guard let original else { return }
        do {
            let definition = try loadDefinition(original.id)
            self.original = definition.summary
            data.draft = Rules.draft(from: definition)
            data.issues = Rules.issues(data.draft)
            data.saveError = nil; data.canReload = false; data.nameError = nil
        } catch let error as SmartPlaylistError {
            show(error)
        } catch {
            show(.databaseUnavailable)
        }
    }

    func cancel() { end(.cancelled) }

    var actions: SmartPlaylistRuleEditorActions {
        SmartPlaylistRuleEditorActions(edit: { [weak self] in self?.edit($0) }, save: { [weak self] in self?.save() },
                                       cancel: { [weak self] in self?.cancel() }, reload: { [weak self] in self?.reload() })
    }
}

/// The form's content for a sheet: the view on the controller's state, at the size the sheet opens at.
struct SmartPlaylistRuleEditorLive: View {
    @ObservedObject var controller: SmartPlaylistRuleEditorController

    var body: some View {
        SmartPlaylistRuleEditor(data: controller.data, actions: controller.actions)
            .frame(minWidth: FlayerMetrics.smartPlaylistEditorMinimumWidth, idealWidth: FlayerMetrics.smartPlaylistEditorSize.width,
                   minHeight: FlayerMetrics.smartPlaylistEditorSize.height * 0.75, idealHeight: FlayerMetrics.smartPlaylistEditorSize.height)
    }
}
