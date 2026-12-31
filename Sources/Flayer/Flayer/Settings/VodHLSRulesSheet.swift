import AppKit
import SwiftUI

extension FlayerMetrics {
    static let vodHLSRulesSheetWidth: CGFloat = 520
    static let vodHLSRulesSheetBaseHeight: CGFloat = 420
    static let vodHLSRulesSheetMaxHeight: CGFloat = 560

    static func vodHLSRulesSheetHeight(ruleCount: Int, language: FlayerL10n.Language = .current) -> CGFloat {
        if ruleCount == 0 {
            // The empty overview is longer in the European languages: they start at the largest height and scroll from there.
            switch language {
            case .zhHans, .zhHant, .ja, .ko: return vodHLSRulesSheetBaseHeight
            default: return vodHLSRulesSheetMaxHeight
            }
        }
        return min(vodHLSRulesSheetMaxHeight, max(vodHLSRulesSheetBaseHeight, 330 + CGFloat(ruleCount) * 52))
    }
}

enum VodHLSRulesRules {
    enum Failure: Error, Equatable {
        case empty, limit, paths, duplicate, invalid, storage
        var message: String {
            switch self {
            case .empty: return FL("请打开“识别成对的 CUE-OUT / CUE-IN 标记”，或至少填写一条路径。")
            case .limit: return FL("最多只能有 64 条来源规则。")
            case .paths: return FL("一条规则最多 256 条路径。")
            case .duplicate: return FL("已经有这个来源的规则。")
            case .invalid: return FL("来源地址只能是 http 或 https 的主机地址，不能带路径；每条路径以 / 开头，不能含 ? 或 #。")
            case .storage: return FL("无法保存广告规则，请重试。")
            }
        }
    }

    static func origin(_ value: String) -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = text.contains("://") ? text : "https://" + text
        guard !text.isEmpty, var parts = URLComponents(string: candidate),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              parts.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        parts.path = ""
        return parts.url
    }

    static func paths(_ value: String) -> Set<String> {
        Set(value.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    static func validate(address: String, cue: Bool, paths text: String, existing: [VodHLSRules]) -> Result<VodHLSRules, Failure> {
        let paths = paths(text)
        guard cue || !paths.isEmpty else { return .failure(.empty) }
        guard existing.count < 64 else { return .failure(.limit) }
        guard paths.count <= 256 else { return .failure(.paths) }
        guard let url = origin(address) else { return .failure(.invalid) }
        guard !existing.contains(where: { $0.admits(url) }) else { return .failure(.duplicate) }
        guard let rule = try? VodHLSRules(authorizedOrigin: url, honorTimedCuePairs: cue, exactAdSegmentPaths: paths)
        else { return .failure(.invalid) }
        return .success(rule)
    }

    static func summary(count: Int?) -> String {
        guard let count else { return FL("无法读取广告规则") }
        return count == 0 ? FL("自动识别") : FL("自动识别，另有 \(count) 条来源规则")
    }

    static func host(_ rule: VodHLSRules) -> String {
        let origin = rule.origin
        let host = origin.host ?? ""
        guard let port = origin.port, port != (origin.scheme?.lowercased() == "https" ? 443 : 80) else { return host }
        return host + ":" + String(port)
    }

    static func details(_ rule: VodHLSRules) -> String {
        var parts: [String] = []
        if rule.honorTimedCuePairs { parts.append(FL("识别成对的 CUE 标记")) }
        if rule.exactAdSegmentCount > 0 { parts.append(FL("\(rule.exactAdSegmentCount) 条精确路径")) }
        return parts.joined(separator: " · ")
    }

    static func shouldClose(_ p: FlayerPreferences) -> Bool { !p.allowsVod(.hlsEdits) }

    static func remove(_ rule: VodHLSRules, from list: [VodHLSRules], write: ([VodHLSRules]) throws -> Void) rethrows -> [VodHLSRules] {
        let next = list.filter { $0 != rule }
        if next != list { try write(next) }
        return next
    }
}

struct VodHLSRulesFixture {
    var rules: [VodHLSRules] = []
    var persistent = true
    var readError = false
    var adding = false
    var address = ""
    var cue = true
    var paths = ""
    var failure: VodHLSRulesRules.Failure?
    var height: CGFloat?
}

/// Both editor fields use the widest translated label, even with a toggle between them.
@MainActor
struct VodHLSRuleFields {
    let address: SettingsFieldRow
    let paths: SettingsFieldRow

    init(address: Binding<String>, paths: Binding<String>, invalidAddress: Bool) {
        let origin = FL("来源地址"), path = FL("精确广告路径")
        let originHint = "https://cdn.example.com", pathHint = "/ad/0001.ts" // l10n-ignore
        let column: [(label: String, prompt: String?)] = [(origin, originHint), (path, pathHint)]
        self.address = SettingsFieldRow(label: origin, text: address, prompt: originHint, column: column,
                                        outlined: true, isInvalid: invalidAddress)
        self.paths = SettingsFieldRow(label: path, text: paths, prompt: pathHint, lines: 3...8, column: column, outlined: true)
    }
}

struct VodHLSRulesFooter<Actions: View>: View {
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Spacer()
            actions()
        }
        .flayerLayoutProbe("utility.footer.content")
        .padding(.horizontal, RoomMetrics.toolInset)
        .padding(.top, FlayerSpace.md).padding(.bottom, RoomMetrics.toolFooterBottom)
    }
}

struct VodHLSRulesSheet: View {
    typealias Rules = VodHLSRulesRules

    private struct Limits {
        var seconds = 30.0
        var fraction = 0.05
    }

    private struct Deletion: Equatable {
        let id = UUID()
        let rule: VodHLSRules
        let history: Bool
    }

    let session: FlayerSession
    let close: () -> Void
    let fixture: VodHLSRulesFixture?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var page: FlayerLocal<VodHLSRulesFixture>
    @StateObject private var limits = FlayerLocal(Limits())
    @StateObject private var limitError = FlayerLocal(false)
    @StateObject private var deletion = FlayerLocal<Deletion?>(nil)
    @StateObject private var host = FlayerDialogWindowHolder()
    @FocusState private var editingAddress: Bool

    init(session: FlayerSession, fixture: VodHLSRulesFixture? = nil, close: @escaping () -> Void) {
        self.session = session
        self.fixture = fixture
        self.close = close
        _page = StateObject(wrappedValue: FlayerLocal(fixture ?? VodHLSRulesFixture()))
    }

    private var unavailable: Bool { fixture == nil && Rules.shouldClose(FlayerPreferencesStore.shared.value) }
    private var persistent: Bool { fixture?.persistent ?? FlayerPreferencesStore.shared.value.persistHistory }
    private var canAdd: Bool { !page.value.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var height: CGFloat {
        if let height = fixture?.height { return height }
        if page.value.adding { return FlayerMetrics.vodHLSRulesSheetMaxHeight }
        if page.value.readError { return FlayerMetrics.vodHLSRulesSheetBaseHeight }
        return FlayerMetrics.vodHLSRulesSheetHeight(ruleCount: page.value.rules.count)
    }

    var body: some View {
        UtilityPanelPage(title: FL("广告规则"), inRoom: true) {
            if page.value.adding {
                editor.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else {
                overview.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        } footer: { footer }
        .frame(width: FlayerMetrics.vodHLSRulesSheetWidth)
        // Use the preferred height for a presenting sheet, but accept a smaller
        // safe-area proposal (the title bar in the offscreen utility window).
        .frame(idealHeight: height, maxHeight: height, alignment: .top)
        .background(FlayerDialogWindowReader(holder: host))
        .background { shortcuts }
        .onChange(of: unavailable, initial: true) { if unavailable { close() } }
        .onChange(of: persistent, initial: true) { reload() }
        .task(id: deletion.value) {
            if let item = deletion.value { await confirmDeletion(item) }
        }
        .onExitCommand {
            guard !FlayerInputOwnership.composingForCurrentEvent else { return }
            if page.value.adding { switchPage(adding: false) } else { close() }
        }
        .modifier(VodSourceSheetGround())
        .flayerTextScaleRoot().flayerHostedRoot()
    }

    @ViewBuilder private var overview: some View {
        if page.value.readError {
            FlayerEmptyState(symbol: "exclamationmark.triangle", title: FL("无法读取广告规则"),
                             message: FL("请稍后重试。"), actionTitle: FL("重试"), action: reload, scale: .small)
        } else {
            if !page.value.persistent { SettingsNote(text: FL("播放历史已关闭，这里的规则只保存到退出 Flayer 为止。")) }
            automatic
            Section(FL("来源规则")) {
                SettingsNote(text: FL("为某个来源明确指定要跳过的内容。有来源规则时，这个来源只按规则跳过。"))
                if page.value.rules.isEmpty {
                    FlayerEmptyState(symbol: "scissors", title: FL("还没有来源规则"), message: FL("自动识别不够准时，可以为某个来源单独添加规则。"),
                                     actionTitle: FL("添加规则…"), action: { switchPage(adding: true) }, scale: .small)
                } else {
                    ForEach(page.value.rules, id: \.origin) { rule in ruleRow(rule) }
                    SettingsButton(FL("添加规则…")) { switchPage(adding: true) }
                }
                if let failure = page.value.failure { warning(failure) }
            }
        }
    }

    private func ruleRow(_ rule: VodHLSRules) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            VStack(alignment: .leading) {
                Text(verbatim: Rules.host(rule)).flayerFont(.rowLabel).fixedSize(horizontal: false, vertical: true)
                Text(Rules.details(rule)).settingsCaption()
            }
            .accessibilityElement(children: .combine)
            Spacer()
            FlayerIconButton(symbol: "trash", label: FL("删除这条规则"), size: FlayerMetrics.rowButton) {
                guard fixture == nil, !unavailable, deletion.value == nil else { return }
                deletion.value = Deletion(rule: rule, history: persistent)
            }
        }
    }

    private func warning(_ error: Rules.Failure) -> some View {
        FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: error.message)
    }

    private var automatic: some View {
        let value = limits.value
        let seconds = Int(value.seconds.rounded())
        let percent = Int((value.fraction * 100).rounded())
        return Section(FL("自动识别")) {
            SettingsNote(text: FL("没有来源规则时，Flayer 只在广告段与正片明显分开、且总时长不超过下面两个上限时才跳过。拿不准时不跳。"))
            SettingsStepperRow(title: FL("单段广告最长"),
                               value: Binding(get: { seconds }, set: { update(seconds: Double($0), fraction: value.fraction) }),
                               range: 5...60, step: 5, displayValue: FL("\(seconds) 秒"))
            SettingsStepperRow(title: FL("每集最多去掉"),
                               value: Binding(get: { percent }, set: { update(seconds: value.seconds, fraction: Double($0) / 100) }),
                               range: 1...10, step: 1, displayValue: FlayerL10n.percent(value.fraction))
            SettingsButton(FL("恢复默认")) { update(seconds: 30, fraction: 0.05) }
            if limitError.value { warning(.storage) }
        }
    }

    private var editor: some View {
        let fields = VodHLSRuleFields(address: field(\.address), paths: field(\.paths),
                                      invalidAddress: page.value.failure == .invalid || page.value.failure == .duplicate)
        return Section(FL("添加来源规则")) {
            FlayerArrangementGroup {
                fields.address
                    .focused($editingAddress)
                    .onSubmit {
                        guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                        add()
                    }
                    .onAppear { if fixture == nil { editingAddress = true } }
                Toggle(FL("识别成对的 CUE-OUT / CUE-IN 标记"), isOn: field(\.cue))
                fields.paths
            }
            Text(FL("每行一条，以 / 开头。路径只保存校验值，保存后无法再查看原文。")).settingsCaption()
            if let failure = page.value.failure { warning(failure) }
        }
    }

    private func field<T>(_ path: WritableKeyPath<VodHLSRulesFixture, T>) -> Binding<T> {
        Binding(get: { page.value[keyPath: path] }, set: { value in
            page.value[keyPath: path] = value
            page.value.failure = nil
        })
    }

    private var footer: some View {
        VodHLSRulesFooter {
            if page.value.adding {
                FlayerPillButton(title: FL("取消"), size: .regular, isCancel: true) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    switchPage(adding: false)
                }
                FlayerPillButton(title: FL("添加"), style: .prominent, size: .regular, isEnabled: canAdd, isDefault: true) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    add()
                }
            } else {
                FlayerPillButton(title: FL("完成"), style: .prominent, size: .regular, isDefault: true, action: close)
            }
        }
    }

    private var shortcuts: some View {
        Group {
            Button(FL("完成"), action: close).keyboardShortcut("w", modifiers: .command)
            if page.value.adding {
                Button(FL("添加")) {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    add()
                }
                .keyboardShortcut(.return, modifiers: .command).disabled(!canAdd)
            }
        }
        .frame(width: 0, height: 0).clipped().accessibilityHidden(true).allowsHitTesting(false)
    }

    private func switchPage(adding: Bool) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
            page.value.address = ""
            page.value.paths = ""
            page.value.cue = true
            page.value.failure = nil
            page.value.adding = adding
        }
    }

    private func reload() {
        guard fixture == nil, !unavailable else { return }
        deletion.value = nil
        limitError.value = false
        do {
            let backend = session.vodPlayback
            let rules = try backend.hlsRules()
            let settings = try backend.hlsAutomaticThresholds()
            limits.value = Limits(seconds: settings.maximumGroupSeconds, fraction: settings.maximumRemovedFraction)
            page.value = VodHLSRulesFixture(rules: rules, persistent: backend.profiles.isPersistent)
        } catch VodPlayerError.disabled { close() }
        catch { page.value = VodHLSRulesFixture(readError: true) }
    }

    private func update(seconds: Double, fraction: Double) {
        guard fixture == nil, !unavailable, !page.value.adding else { return }
        do {
            let settings = try VodHLSAutomaticThresholds(maximumGroupSeconds: seconds, maximumRemovedFraction: fraction)
            try session.vodPlayback.setHLSAutomaticThresholds(settings)
            limits.value = Limits(seconds: seconds, fraction: fraction)
            limitError.value = false
        } catch VodPlayerError.disabled { close() }
        catch { limitError.value = true }
    }

    private func add() {
        guard fixture == nil, !unavailable, page.value.adding, canAdd else { return }
        do {
            // Preserve other writers' changes while the edit form was open.
            let existing = try session.vodPlayback.hlsRules()
            switch Rules.validate(address: page.value.address, cue: page.value.cue, paths: page.value.paths, existing: existing) {
            case .failure(let error):
                page.value.failure = error
            case .success(let rule):
                let next = existing + [rule]
                try session.vodPlayback.setHLSRules(next)
                page.value.rules = next
                switchPage(adding: false)
            }
        } catch VodPlayerError.disabled { close() }
        catch { page.value.failure = .storage }
    }

    private func confirmDeletion(_ item: Deletion) async {
        defer { if deletion.value == item { deletion.value = nil } }
        guard fixture == nil, !Task.isCancelled, !unavailable, let window = host.window else { return }
        let alert = NSAlert()
        alert.messageText = FL("删除“\(Rules.host(item.rule))”的来源规则？")
        alert.informativeText = FL("这条规则里的路径无法再查看，删除后需要重新填写。")
        alert.addButton(withTitle: FL("删除", context: "hlsRule")).hasDestructiveAction = true
        alert.addButton(withTitle: FL("取消"))
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn, !Task.isCancelled,
              deletion.value == item, item.history == persistent, !unavailable else { return }
        do {
            let existing = try session.vodPlayback.hlsRules()
            let next = try Rules.remove(item.rule, from: existing) { try session.vodPlayback.setHLSRules($0) }
            withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                page.value.failure = nil
                page.value.rules = next
            }
        } catch VodPlayerError.disabled { close() }
        catch { page.value.failure = .storage }
    }
}
