import AppKit
import SwiftUI

/// Checkbox metrics read directly from the native macOS checkbox control (no hardcoded indent constant).
@MainActor
enum FlayerCheckboxMetrics {
    static var labelLeadingInset: CGFloat {
        let button = NSButton(checkboxWithTitle: "A", target: nil, action: nil)
        button.sizeToFit()
        if let cell = button.cell as? NSButtonCell {
            let rect = cell.titleRect(forBounds: NSRect(origin: .zero, size: button.fittingSize))
            if rect.minX > 0 { return rect.minX }
        }
        return FlayerSpace.xl
    }
}

enum CreatorEditor {
    case creator(CreatorRowModel?)
    case feed, rename(CreatorFeedListing), address(CreatorFeedListing), source(CreatorFeedListing)

    var title: String {
        switch self {
        case .creator(let row): row == nil ? FL("添加创作者") : FL("编辑创作者")
        case .feed: FL("添加订阅链接")
        case .rename: FL("重命名订阅链接")
        case .address(let feed): FL("更换“\(verbatim: feed.name)”的地址")
        case .source(let feed): FL("“\(verbatim: feed.name)”的来源设置")
        }
    }

    var symbol: String {
        if case .creator = self { return "person.2" }
        return "dot.radiowaves.up.forward"
    }

    var message: String? {
        switch self {
        case .creator: FL("记下你常看的人或频道的主页，点“打开主页”在浏览器里看。")
        case .feed: FL("粘贴任何 RSS 或 Atom 地址。添加后点刷新获取条目。")
        case .rename: nil
        case .address: FL("已读状态和已有条目会保留。")
        case .source: FL("原订阅地址失效时，Flayer 可以从同一网站的公开主页找回新的订阅地址。只读取你在这里授权的主页。")
        }
    }

    var confirm: String {
        switch self {
        case .creator(nil), .feed: FL("添加")
        case .creator, .source: FL("保存")
        case .rename: FL("重命名")
        case .address: FL("更换")
        }
    }
}

enum CreatorEditResult {
    case creator(UUID, host: String?), newFeed(UUID), changedAddress(UUID, needsHomepage: Bool), settings(UUID), reload
}

struct CreatorEditorDraft {
    enum Field: CaseIterable { case name, address }
    var name = ""
    var address = ""
    var origin: URL?
    var recovery = false
    var confirmed = false
    var index = false
    var reading = false
    var reenter = false
    var visited: Set<Field> = []
}

enum CreatorHomepageDecision: Equatable {
    case prefill(URL)
    case close(reload: Bool)
    case reenter
}

enum CreatorEditorRules {
    @MainActor static func claimFirstRead(_ started: FlayerLocal<Bool>) -> Bool {
        guard !started.value else { return false }
        started.value = true
        return true
    }

    @MainActor static func creatorHomepage(_ id: UUID, read: (UUID) async throws -> URL) async -> CreatorHomepageDecision {
        do {
            let address = try await read(id)
            guard CreatorFeedInput.url(address.absoluteString) != nil else { return .reenter }
            return .prefill(address)
        } catch CreatorFeedError.notFound { return .close(reload: true) }
        catch CreatorFeedError.disabled { return .close(reload: false) }
        catch is CancellationError { return .close(reload: false) }
        catch { return .reenter }
    }

    static var changedAddressNotice: String { FL("地址已在别处更改。") }

    @MainActor static func readAddress(_ id: UUID, into draft: CreatorEditorDraft, store: CreatorSubscriptionStore) async throws -> CreatorEditorDraft {
        let current = try await store.feedAddress(for: id)
        var next = draft
        next.origin = current
        next.address = current.absoluteString
        next.visited.remove(.address)
        return next
    }

    static func sourceReadFailed(_ draft: CreatorEditorDraft) -> CreatorEditorDraft {
        var next = draft
        next.recovery = false
        next.confirmed = false
        next.index = false
        next.address = ""
        next.reenter = true
        return next
    }

    static func reenterNotice(_ draft: CreatorEditorDraft, kind: CreatorEditor) -> String? {
        guard draft.reenter, draft.address.isEmpty else { return nil }
        if case .source = kind { return FL("请重新填写主页地址。") }
        return FL("请再次输入主页地址。")
    }

    static func feedName(_ name: String, address: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = trimmed.isEmpty ? CreatorFeedInput.url(address, isFeed: true)?.host : trimmed else { return nil }
        return try? CreatorFeedInput.name(value)
    }

    static var sourceError: String { FL("主页必须是与订阅地址同一网站的 HTTPS 地址，并勾选确认。") }

    static func validSource(_ draft: CreatorEditorDraft) -> Bool {
        guard draft.recovery else { return true }
        guard let origin = draft.origin, CreatorPublicURL.clean(origin.absoluteString) != nil else { return false }
        return CreatorPublicURL.clean(draft.address, origin: origin) != nil
    }

    static func validate(_ draft: CreatorEditorDraft, for kind: CreatorEditor) -> [CreatorEditorDraft.Field: String] {
        var issues: [CreatorEditorDraft.Field: String] = [:]
        let invalidName = CreatorFollowRules.message(for: .invalidName)
        let invalidURL = CreatorFollowRules.message(for: .invalidURL)
        switch kind {
        case .creator:
            if (try? CreatorFeedInput.name(draft.name)) == nil { issues[.name] = invalidName }
            if CreatorFeedInput.url(draft.address) == nil { issues[.address] = invalidURL }
        case .feed:
            if CreatorFeedInput.url(draft.address, isFeed: true) == nil { issues[.address] = invalidURL }
            else if feedName(draft.name, address: draft.address) == nil { issues[.name] = invalidName }
        case .rename:
            if (try? CreatorFeedInput.name(draft.name)) == nil { issues[.name] = invalidName }
        case .address:
            if CreatorFeedInput.url(draft.address, isFeed: true) == nil { issues[.address] = invalidURL }
        case .source:
            if !validSource(draft) { issues[.address] = sourceError }
        }
        return issues
    }

    static func canSave(_ draft: CreatorEditorDraft, for kind: CreatorEditor) -> Bool {
        guard !draft.reading, validate(draft, for: kind).isEmpty else { return false }
        switch kind {
        case .address:
            guard let initial = draft.origin, let proposed = CreatorFeedInput.url(draft.address, isFeed: true) else { return false }
            return CreatorFeedInput.addressKey(initial) != CreatorFeedInput.addressKey(proposed)
        case .source:
            // A read failure is not permission to clear a previously saved source policy.
            return draft.reenter ? draft.recovery && draft.confirmed : !draft.recovery || draft.confirmed
        default: return true
        }
    }

    static func reviewSource(discovered: Bool) -> String {
        discovered ? FL("在原网站的页面里找到") : FL("原地址跳转到了这里")
    }

    @MainActor
    static func save(_ draft: CreatorEditorDraft, kind: CreatorEditor, store: CreatorSubscriptionStore,
                     current: () -> Bool) async throws -> CreatorEditResult {
        guard current() else { throw CreatorFeedError.disabled }
        guard canSave(draft, for: kind) else { throw CreatorFeedError.stale }
        switch kind {
        case .creator(let row):
            let id = try await store.saveCreator(id: row?.id, name: draft.name, homepage: draft.address)
            return .creator(id, host: CreatorFeedInput.url(draft.address)?.host)
        case .feed:
            guard let name = feedName(draft.name, address: draft.address) else { throw CreatorFeedError.invalidName }
            return .newFeed(try await store.subscribe(draft.address, name: name))
        case .rename(let feed):
            let address = try await store.feedAddress(for: feed.id)
            guard current() else { throw CreatorFeedError.disabled }
            try await store.subscribe(address.absoluteString, name: draft.name, replacing: feed.id)
            return .reload
        case .address(let feed):
            guard let expected = draft.origin, let proposed = CreatorFeedInput.url(draft.address, isFeed: true) else {
                throw CreatorFeedError.invalidURL
            }
            let authorised: URL?
            do { authorised = try await store.authorizedRecoveryHomepage(for: feed.id) }
            catch CreatorFeedError.authorizationRequired { authorised = nil }
            guard current() else { throw CreatorFeedError.disabled }
            // The editor baseline and the backend's atomic check fence off a concurrent endpoint edit.
            try await store.changeAddress(of: feed.id, to: draft.address, expecting: expected)
            let lostHomepage = authorised.map { CreatorPublicURL.clean($0.absoluteString, origin: proposed) == nil } ?? false
            return .changedAddress(feed.id, needsHomepage: lostHomepage)
        case .source(let feed):
            let status = try await store.sourceStatus(feed.id)
            guard current() else { throw CreatorFeedError.disabled }
            let enable = draft.recovery
            try await store.configureSource(feed.id, enabled: status.enabled,
                                            authorizedPublicHomepage: enable ? draft.address : nil,
                                            confirmPublicPublisher: enable && draft.confirmed,
                                            usePageIndex: enable && draft.index)
            return .settings(feed.id)
        }
    }
}

/// The shared text dialog fixes its confirmation label to “确定”; this form uses its
/// field and frame directly so rename can say “重命名” and show async storage failures.
struct CreatorEditorForm: View {
    typealias Field = CreatorEditorDraft.Field
    let kind: CreatorEditor
    let store: CreatorSubscriptionStore?
    let isCurrent: () -> Bool
    let finish: (CreatorEditResult?) -> Void
    @StateObject private var draft: FlayerLocal<CreatorEditorDraft>
    @StateObject private var readingStarted = FlayerLocal(false)
    @StateObject private var saving = FlayerLocal(false)
    @StateObject private var problem: FlayerLocal<String?>
    @StateObject private var recoveryTextLeading = FlayerLocal<CGFloat?>(nil)
    @FocusState private var focused: Field?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

    private static let sourceSpace = "creatorSourceRecovery"
    static var feedNamePlaceholder: String { FL("留空则使用网址的域名") }

    init(kind: CreatorEditor, initial: CreatorEditorDraft? = nil, initialProblem: String? = nil, store: CreatorSubscriptionStore? = nil,
         isCurrent: @escaping () -> Bool = { true }, finish: @escaping (CreatorEditResult?) -> Void = { _ in }) {
        self.kind = kind
        self.store = store
        self.isCurrent = isCurrent
        self.finish = finish
        var value = CreatorEditorDraft()
        switch kind {
        case .creator(let row): value.name = row?.name ?? ""; value.reading = row != nil
        case .rename(let feed): value.name = feed.name
        case .address, .source: value.reading = true
        case .feed: break
        }
        _draft = StateObject(wrappedValue: FlayerLocal(initial ?? value))
        _problem = StateObject(wrappedValue: FlayerLocal(initialProblem))
    }

    private var canSave: Bool { !saving.value && isCurrent() && CreatorEditorRules.canSave(draft.value, for: kind) }
    private var issues: [Field: String] {
        CreatorEditorRules.validate(draft.value, for: kind).filter { draft.value.visited.contains($0.key) }
    }
    private var message: String? {
        if let problem = problem.value { return problem }
        if let notice = CreatorEditorRules.reenterNotice(draft.value, kind: kind) { return notice }
        return Field.allCases.compactMap { issues[$0] }.first
    }

    var body: some View {
        FlayerDialogFrame(title: kind.title, symbol: kind.symbol, message: kind.message,
                          confirmTitle: saving.value ? FL("正在保存…") : kind.confirm, canConfirm: canSave,
                          onCancel: { if !saving.value { finish(nil) } }, onConfirm: submit) {
            switch kind {
            case .creator:
                field(.name, label: FL("名称"), placeholder: FL("例如：星环工作室"), first: true)
                field(.address, label: FL("主页"))
            case .feed:
                field(.address, label: FL("地址", context: "feed"), first: true)
                field(.name, label: FL("名称（可选）"), placeholder: Self.feedNamePlaceholder)
            case .rename:
                field(.name, label: FL("名称"), first: true)
            case .address:
                field(.address, label: FL("新地址"), first: true)
            case .source:
                sourceFields
            }
            if let message {
                FlayerFormMessage(text: message).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: message)
        .task { await readOnce() }
        .onChange(of: focused) { old, _ in if let old { draft.value.visited.insert(old) } }
        .onChange(of: isCurrent()) { _, current in if !current { finish(nil) } }
    }

    private func field(_ key: Field, label: String, placeholder: String = "https://", first: Bool = false) -> some View {
        let reading = key == .address && draft.value.reading
        let binding = Binding<String>(get: { key == .name ? draft.value.name : draft.value.address }, set: { value in
            // A user edit clears the notice; a programmatic stale re-read must not clear it.
            problem.value = nil
            if key == .name { draft.value.name = value; return }
            draft.value.address = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if draft.value.address.isEmpty { draft.value.index = false }
            if case .source = kind { draft.value.confirmed = false }
        })
        return FlayerFormLabelRow(label: label) {
            FlayerField(placeholder: reading ? FL("正在读取…") : placeholder, text: binding, autofocus: first && store != nil,
                        isInvalid: issues[key] != nil, onSubmit: submit)
                .focused($focused, equals: key)
                .accessibilityLabel(label)
                .accessibilityHint(issues[key] ?? (key == .address ? problem.value : nil) ?? "")
                .disabled(reading || saving.value)
        }
    }

    private func check(_ title: String, on: Binding<Bool>) -> some View {
        Toggle(isOn: on) {
            Text(title).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.checkbox).accessibilityLabel(title)
        .disabled(draft.value.reading || saving.value)
        .onChange(of: on.wrappedValue) { _, _ in problem.value = nil }
    }

    @ViewBuilder private var sourceFields: some View {
        if draft.value.reading { Text(FL("正在读取…")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary) }
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Toggle(isOn: $draft.value.recovery) {
                Text(FL("允许从主页找回订阅")).flayerFont(.body).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .flayerLayoutProbe("creator.recovery.text")
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.sourceSpace)).minX } action: { x in
                        if x > 0, abs((recoveryTextLeading.value ?? -1) - x) > 0.25 { recoveryTextLeading.value = x }
                    }
            }
            .toggleStyle(.checkbox).accessibilityLabel(FL("允许从主页找回订阅"))
            .disabled(draft.value.reading || saving.value)
            .onChange(of: draft.value.recovery) { _, _ in problem.value = nil }
            if draft.value.recovery {
                FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) {
                    field(.address, label: FL("主页地址"))
                    check(FL("我确认这是我自己的、或已获授权公开发布内容的主页（公开发布方）"), on: $draft.value.confirmed)
                    check(FL("读取主页的公开文章索引"), on: $draft.value.index).disabled(draft.value.address.isEmpty)
                    Text(FL("主页没有订阅地址时，按主页公开的文章列表生成条目。"))
                        .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                .flayerLayoutProbe("creator.recovery.block")
                .padding(.leading, recoveryTextLeading.value ?? FlayerCheckboxMetrics.labelLeadingInset)
            }
        }
        .coordinateSpace(name: Self.sourceSpace)
    }

    private func readOnce() async {
        guard let store, draft.value.reading else { return }
        guard isCurrent() else { finish(nil); return }
        guard CreatorEditorRules.claimFirstRead(readingStarted) else { return }
        defer { draft.value.reading = false }
        do {
            switch kind {
            case .creator(let creator?):
                let decision = await CreatorEditorRules.creatorHomepage(creator.id) { id in try await store.creatorHomepage(for: id) }
                guard isCurrent() else { return }
                switch decision {
                case .prefill(let url): draft.value.address = url.absoluteString
                case .close(let reload): finish(reload ? .reload : nil)
                case .reenter: draft.value.reenter = true
                }
            case .address(let feed):
                let next = try await CreatorEditorRules.readAddress(feed.id, into: draft.value, store: store)
                guard isCurrent() else { return }
                draft.value = next
            case .source(let feed):
                let status = try await store.sourceStatus(feed.id)
                guard isCurrent() else { return }
                let address = try await store.feedAddress(for: feed.id)
                guard isCurrent() else { return }
                draft.value.origin = address
                let home = try await store.authorizedRecoveryHomepage(for: feed.id)
                guard isCurrent() else { return }
                guard !status.recoveryEnabled || home != nil else {
                    draft.value = CreatorEditorRules.sourceReadFailed(draft.value)
                    return
                }
                draft.value.recovery = status.recoveryEnabled
                draft.value.index = status.pageIndexEnabled
                draft.value.address = home?.absoluteString ?? ""
                draft.value.confirmed = home != nil
            default: break
            }
        } catch CreatorFeedError.notFound { finish(.reload) }
        catch CreatorFeedError.disabled { finish(nil) }
        catch {
            guard isCurrent() else { return }
            if case .source = kind { draft.value = CreatorEditorRules.sourceReadFailed(draft.value) }
            else { problem.value = CreatorFollowRules.message(for: (error as? CreatorFeedError) ?? .storage) }
        }
    }

    private func submit() {
        guard let store, canSave else { return }
        saving.value = true
        let submitted = draft.value
        Task { @MainActor in
            defer { saving.value = false }
            do {
                let outcome = try await CreatorEditorRules.save(submitted, kind: kind, store: store, current: isCurrent)
                finish(isCurrent() ? outcome : nil)
            } catch CreatorFeedError.disabled { finish(nil) }
            catch CreatorFeedError.notFound { finish(.reload) }
            catch CreatorFeedError.stale {
                if case .address(let feed) = kind { await reloadChangedAddress(feed.id, store: store) }
                else { problem.value = CreatorFollowRules.message(for: .stale) }
            }
            catch CreatorFeedError.authorizationRequired { problem.value = CreatorEditorRules.sourceError }
            catch { problem.value = CreatorFollowRules.message(for: (error as? CreatorFeedError) ?? .storage) }
        }
    }

    private func reloadChangedAddress(_ id: UUID, store: CreatorSubscriptionStore) async {
        guard isCurrent() else { finish(nil); return }
        // If the re-read itself fails, never let the form submit against the obsolete address.
        draft.value.origin = nil
        do {
            let next = try await CreatorEditorRules.readAddress(id, into: draft.value, store: store)
            guard isCurrent() else { finish(nil); return }
            draft.value = next
            problem.value = CreatorEditorRules.changedAddressNotice
        } catch CreatorFeedError.disabled { finish(nil) }
        catch CreatorFeedError.notFound { finish(.reload) }
        catch is CancellationError { finish(nil) }
        catch {
            guard isCurrent() else { finish(nil); return }
            problem.value = CreatorFollowRules.message(for: (error as? CreatorFeedError) ?? .storage)
        }
    }
}

struct CreatorReviewForm: View {
    let id: UUID
    let name: String
    let preview: CreatorRecoveryPreview
    var store: CreatorSubscriptionStore?
    var isCurrent: () -> Bool = { true }
    var finish: (Bool?) -> Void = { _ in }
    @StateObject private var saving = FlayerLocal(false)
    @StateObject private var errorText = FlayerLocal<String?>(nil)
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(alignment: .top, spacing: FlayerSpace.md) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.flayerGlyph(FlayerMetrics.dialogIconGlyph, weight: .semibold)).foregroundStyle(FlayerPalette.warning)
                    .frame(width: FlayerMetrics.actionIconTile, height: FlayerMetrics.actionIconTile)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile).fill(FlayerPalette.selectedFill))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    FlayerShortText(text: FL("这个地址可能不是原来的栏目"), style: .sectionTitle)
                        .foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    FlayerDialogMessage(text: FL("“\(verbatim: name)”原来的地址已无法使用。Flayer 找到了一个可能的新地址，请确认是不是同一个栏目再采用。"))
                }
            }
            FlayerForm(minimumColumn: FlayerMetrics.formLabelColumn * max(textScale, 1)) {
                FlayerFormLabelRow(label: FL("新地址"), labelAtTop: true) {
                    Text(verbatim: preview.address.absoluteString).flayerFont(.body)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).accessibilityLabel(FL("新地址"))
                        .accessibilityValue(preview.address.absoluteString)
                }
                FlayerFormLabelRow(label: FL("条目数")) {
                    Text(CreatorFollowRules.count(preview.itemCount)).flayerFont(.body)
                }
                FlayerFormLabelRow(label: FL("来源")) {
                    // The current backend stages only an advertised feed; discovered is a timestamp, not the route.
                    Text(CreatorEditorRules.reviewSource(discovered: true)).flayerFont(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = errorText.value {
                    FlayerFormMessage(text: error).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
            HStack(spacing: FlayerSpace.sm) {
                Spacer()
                FlayerPillButton(title: FL("不采用"), style: .secondary, isEnabled: !saving.value, isCancel: true) { decide(false) }
                    .accessibilityLabel(FL("不采用"))
                FlayerPillButton(title: saving.value ? FL("正在保存…") : FL("采用"), style: .prominent, isEnabled: !saving.value,
                                 isDefault: true) { decide(true) }.accessibilityLabel(FL("采用"))
            }
        }
        .padding(FlayerSpace.xl)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: errorText.value)
        .onChange(of: isCurrent()) { _, current in if !current { finish(nil) } }
    }

    private func decide(_ accept: Bool) {
        guard let store, !saving.value, isCurrent() else { return }
        saving.value = true
        Task { @MainActor in
            defer { saving.value = false }
            do {
                guard isCurrent() else { finish(nil); return }
                if accept { _ = try await store.confirmReplacement(feed: id, candidate: preview.id) }
                else { try await store.dismissReplacement(feed: id, candidate: preview.id) }
                finish(isCurrent() ? accept : nil)
            } catch CreatorFeedError.disabled { finish(nil) }
            catch CreatorFeedError.stale { errorText.value = FL("这个建议已过期，请重新刷新。") }
            catch { errorText.value = CreatorFollowRules.message(for: (error as? CreatorFeedError) ?? .storage) }
        }
    }
}

struct CreatorDeleteForm: View {
    let selection: CreatorSelection
    let name: String
    let finish: (Bool?) -> Void

    var body: some View {
        let isCreator: Bool = { if case .creator = selection { return true }; return false }()
        let title = isCreator ? FL("删除创作者“\(verbatim: name)”？") : FL("删除订阅链接“\(verbatim: name)”？")
        let message = isCreator ? FL("只从 Flayer 里删除，不影响对方的主页。") : FL("已获取的条目和已读状态会一起删除，无法撤销。")
        FlayerDialogFrame(title: title, symbol: "trash", message: message, confirmTitle: isCreator ? FL("删除", context: "creator") : FL("删除", context: "feed"),
                          isDestructive: true, onCancel: { finish(nil) }, onConfirm: { finish(true) }) { EmptyView() }
    }
}
