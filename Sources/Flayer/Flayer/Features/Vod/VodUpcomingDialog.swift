import SwiftUI

struct VodUpcomingDraft: Equatable {
    enum Field: CaseIterable { case title, year, season }
    var title = ""
    var year = ""
    var season = ""
    var visited: Set<Field> = []
}

enum VodUpcomingRules {
    private static func number(_ raw: String, in range: ClosedRange<Int>) -> Int? {
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
              let result = Int(raw), range.contains(result) else { return nil }
        return result
    }

    static func validate(_ draft: VodUpcomingDraft) -> [VodUpcomingDraft.Field: String] {
        var messages: [VodUpcomingDraft.Field: String] = [:]
        if VodFollowState.plain(draft.title) == nil || VodNormalizedTitle.parse(draft.title).normalizedTitle.isEmpty {
            messages[.title] = FL("片名里不能有网址或特殊符号。")
        }
        if !draft.year.isEmpty && number(draft.year, in: 1900...2100) == nil {
            messages[.year] = FL("年份要在 1900 到 2100 之间。")
        }
        if !draft.season.isEmpty && number(draft.season, in: 0...99) == nil {
            messages[.season] = FL("季要在 0 到 99 之间。")
        }
        return messages
    }

    static func visibleIssues(_ draft: VodUpcomingDraft) -> [VodUpcomingDraft.Field: String] {
        let hasTitle = !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return validate(draft).filter { draft.visited.contains($0.key) && ($0.key != .title || hasTitle) }
    }

    static func canSubmit(_ draft: VodUpcomingDraft) -> Bool { validate(draft).isEmpty }

    static func parsed(_ draft: VodUpcomingDraft) -> (String, Int?, Int?)? {
        guard canSubmit(draft), let title = VodFollowState.plain(draft.title) else { return nil }
        return (title, Int(draft.year), Int(draft.season))
    }

    static func outcome(for error: VodFollowError?, existing: Bool, title: String) -> String? {
        if existing { return FL("已经在追更“\(verbatim: title)”。") }
        guard let error else { return nil }
        if error == .invalidInput, VodNormalizedTitle.parse(title).season != nil {
            return FL("片名里写的季和“季”一栏不一致。")
        }
        return VodFollowListRules.message(for: error)
    }

    @MainActor static func save(_ draft: VodUpcomingDraft, in discovery: VodDiscoveryCenter) throws -> (id: UUID, existing: Bool) {
        guard let (title, year, season) = parsed(draft) else { throw VodFollowError.invalidInput }
        let before = Set(try discovery.list().map(\.id))
        let item = try discovery.subscribeUpcoming(title: title, year: year, season: season)
        return (item.id, before.contains(item.id))
    }
}

struct VodUpcomingForm: View {
    typealias Field = VodUpcomingDraft.Field
    @StateObject private var draft: FlayerLocal<VodUpcomingDraft>
    @StateObject private var exists: FlayerLocal<Bool>
    @StateObject private var saving = FlayerLocal(false)
    @StateObject private var error = FlayerLocal<VodFollowError?>(nil)
    @FocusState private var focused: Field?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private let session: FlayerSession?
    private let finish: (UUID?) -> Void

    init(draft: VodUpcomingDraft, exists: Bool = false, session: FlayerSession? = nil, finish: @escaping (UUID?) -> Void = { _ in }) {
        _draft = StateObject(wrappedValue: FlayerLocal(draft))
        _exists = StateObject(wrappedValue: FlayerLocal(exists))
        self.session = session
        self.finish = finish
    }

    private var canSubmit: Bool { !saving.value && (exists.value || VodUpcomingRules.canSubmit(draft.value)) }
    private var title: String {
        if exists.value { return FL("完成") }
        return saving.value ? FL("正在保存…") : FL("提前追更")
    }
    private var allowed: Bool {
        guard let session else { return true }
        return (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsVod(.upcomingSubscriptions)
    }

    static func feedback(issues: [Field: String], error: VodFollowError?, existing: Bool, title: String) -> FlayerFormMessage? {
        if let issue = Field.allCases.compactMap({ issues[$0] }).first { return FlayerFormMessage(text: issue) }
        guard let text = VodUpcomingRules.outcome(for: error, existing: existing, title: title) else { return nil }
        return FlayerFormMessage(text: text, tone: existing ? .info : .warning)
    }

    var body: some View {
        let issues = VodUpcomingRules.visibleIssues(draft.value)
        let message = Self.feedback(issues: issues, error: error.value, existing: exists.value, title: draft.value.title)
        FlayerDialogFrame(title: FL("提前追更未开播的剧"), symbol: "bell",
                          message: FL("源里出现第 1 集时，会在首页和“追更”里提醒你。"),
                          confirmTitle: title, canConfirm: canSubmit, onCancel: { finish(nil) }, onConfirm: submit) {
            field(.title, label: FL("片名"), placeholder: FL("例如：晴空物语"), value: $draft.value.title, issue: issues[.title])
            field(.year, label: FL("年份（可选）"), placeholder: FL("例如：2027"), value: $draft.value.year, issue: issues[.year])
            field(.season, label: FL("季（可选）"), placeholder: FL("例如：2"), value: $draft.value.season, issue: issues[.season])
            if let message {
                message.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: message?.text)
        .onChange(of: focused) { old, _ in if let old { draft.value.visited.insert(old) } }
        .onChange(of: allowed) { _, active in if !active { finish(nil) } }
    }

    private func field(_ key: Field, label: String, placeholder: String, value: Binding<String>, issue: String?) -> some View {
        FlayerFormLabelRow(label: label) {
            FlayerField(placeholder: placeholder, text: value, autofocus: session != nil && key == .title,
                        monospacedDigits: key != .title, isInvalid: issue != nil, onSubmit: submit)
                .focused($focused, equals: key)
                .accessibilityLabel(label).accessibilityHint(issue ?? "")
                .disabled(saving.value || exists.value)
                .onChange(of: value.wrappedValue) { _, _ in error.value = nil }
        }
    }

    private func submit() {
        guard canSubmit, let session else { return }
        guard allowed, !exists.value else { finish(nil); return }
        saving.value = true
        defer { saving.value = false }
        do {
            let result = try VodUpcomingRules.save(draft.value, in: session.vod.discovery)
            if result.existing { exists.value = true; error.value = nil; return }
            finish(result.id)
            VodFollowVoice.announce(FL("已提前追更“\(verbatim: draft.value.title)”"))
        } catch VodFollowError.disabled { finish(nil) }
        catch { self.error.value = (error as? VodFollowError) ?? .storage }
    }
}

enum VodUpcomingDialog {
    @MainActor static func present(session: FlayerSession, title: String? = nil, year: Int? = nil) async -> UUID? {
        let preferences = session.attachedPreferences ?? FlayerPreferencesStore.shared
        guard preferences.value.allowsVod(.upcomingSubscriptions) else { return nil }
        let draft = VodUpcomingDraft(title: title ?? "", year: year.map(String.init) ?? "")
        let result: UUID? = await FlayerDialog.run(window: session.window, width: FlayerMetrics.dialogWidth) { finish in
            VodUpcomingForm(draft: draft, session: session, finish: finish)
        }
        guard let result, preferences.value.allowsVod(.upcomingSubscriptions) else { return nil }
        VodFollowFocusRequest.current(session).id = result
        session.ui.vodPageMode = .follow
        return result
    }
}
