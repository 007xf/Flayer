import SwiftUI

// S8: the settings of one source (UI spec 7): its own time-out and page count, the adult flag, and its own network settings. The rules
// are values (`VodSourceSettingsRules`); the form draws a draft; `VodSourceSettingsLive` reads the store and saves in the order of 7.5.

// MARK: - The draft and what surrounds it

/// What the form edits. A field that the chosen way of connecting does not use keeps its text but is not saved.
struct VodSourceSettingsDraft: Equatable {
    enum Route: Hashable { case standard, doh, proxy }

    /// Seconds; nil follows the default.
    var timeout: Double? = nil
    /// nil follows the global count.
    var pages: Int? = nil
    var adult = false
    var userAgent = ""
    var route = Route.standard
    var resolver = ""
    var resolverBootstrapIP = ""
    var proxy = ""
}

/// How the stored network settings of the source stand (spec 7.4).
enum VodSourceNetworkState: Equatable {
    /// Readable: a policy, or none.
    case normal
    /// The table of all policies is damaged.
    case unreadable
    /// The address of the source changed since the settings were saved: they are paused until they are saved again.
    case sourceChanged
    /// The source is imported and has a stored DoH or proxy route, which it may not use.
    case importedRoute
}

/// The sections of the page that the switches leave (spec 8).
struct VodSourceSettingsSections: Equatable {
    var search = false
    var content = false
    var network = false

    static func make(_ f: VodSourceManagerFeatures) -> Self {
        Self(search: f.vodEnabled && f.perSourceSearch, content: f.vodEnabled, network: f.vodEnabled && f.network)
    }
}

/// What the page knows about the source and its surroundings, apart from the draft.
struct VodSourceSettingsContext: Equatable {
    var name: String
    var host: String
    var origin: VodSourceOrigin = .manual
    /// The source is restricted to public addresses (an imported or subscribed one): its route controls are disabled.
    var restrictsRoutes = false
    var sections = VodSourceSettingsSections()
    var networkState = VodSourceNetworkState.normal
    /// The global page count (`supplyOptions.maxPages`).
    var globalPages = 8
    /// "显示成人内容" is off: the adult filter is in force.
    var adultFilterActive = true
    /// The name alone looks like an adult category (the reason of `hiddenReason(for:)`).
    var nameLooksAdult = false
    /// The values as stored.
    var saved = VodSourceSettingsDraft()
}

/// What the page says besides the draft: the last test, what was refused and where, and whether a save runs.
struct VodSourceSettingsStatus: Equatable {
    var test = VodSourceOutcome.none
    /// The refusal of a field (the error of building the policy or of saving it).
    var fieldError: VodNetworkPolicyError? = nil
    /// The line under the form.
    var message: String? = nil
    var isSaving = false
}

/// Which row of the form an error belongs to.
enum VodSourceSettingsField: Hashable {
    case userAgent, resolver, proxy, route
}

// MARK: - Rules

@MainActor
enum VodSourceSettingsRules {
    static var pageTitle: String { FL("源设置") }

    /// Clears stale refusal messages and previous/in-flight connectivity test results after the user edits or clears the draft.
    static func invalidateAfterEdit(_ status: inout VodSourceSettingsStatus) {
        status.fieldError = nil
        status.message = nil
        status.test = .none
    }

    // MARK: Draft and context

    static func draft(from source: VodSource) -> VodSourceSettingsDraft {
        VodSourceSettingsDraft(timeout: source.searchTimeout, pages: source.maximumSearchPages, adult: source.adult)
    }

    /// The stored values of a source and how its network settings stand. A paused record (`.sourceChanged`) is read from the table
    /// itself, because `networkPolicy(for:)` throws and hands nothing over then.
    static func saved(source: VodSource, preferences p: FlayerPreferences) -> (draft: VodSourceSettingsDraft, state: VodSourceNetworkState) {
        var draft = draft(from: source)
        guard p.allowsVod(.networkPolicy) else { return (draft, .normal) }
        if p.vodSourcePolicies.unreadable { return (draft, .unreadable) }
        func fill(_ policy: VodSourceNetworkPolicy, routes: Bool) {
            draft.userAgent = policy.userAgent ?? ""
            guard routes else { return }
            if let resolver = policy.resolver {
                draft.route = .doh
                draft.resolver = resolver.absoluteString
                draft.resolverBootstrapIP = policy.resolverBootstrapIP ?? ""
            } else if let proxy = policy.proxy {
                draft.route = .proxy
                draft.proxy = proxy.absoluteString
            }
        }
        do {
            if let policy = try p.networkPolicy(for: source) { fill(policy, routes: !source.publicNetworkOnly) }
            return (draft, .normal)
        } catch VodNetworkPolicyError.sourceChanged {
            if let row = p.vodSourcePolicies.rows[source.id.uuidString] { fill(row.policy, routes: !source.publicNetworkOnly) }
            return (draft, .sourceChanged)
        } catch VodNetworkPolicyError.importedRouteNotAllowed {
            if let row = p.vodSourcePolicies.rows[source.id.uuidString] { fill(row.policy, routes: false) }
            return (draft, .importedRoute)
        } catch {
            return (draft, .normal)
        }
    }

    /// The context of the page from the store; nil when the source no longer exists.
    static func context(store: VodStore, sourceID: UUID) -> VodSourceSettingsContext? {
        guard let source = store.sources.first(where: { $0.id == sourceID }) else { return nil }
        let p = store.preferencesProvider().value
        let features = VodSourceManagerFeatures.make(p)
        let saved = saved(source: source, preferences: p)
        let reason = store.hiddenReason(for: sourceID)
        return VodSourceSettingsContext(
            name: source.name, host: source.hostDisplay, origin: shownOrigin(source.origin, features: features),
            restrictsRoutes: source.publicNetworkOnly, sections: .make(features), networkState: saved.state,
            globalPages: store.supplyOptions.maxPages, adultFilterActive: features.adultFilterActive,
            nameLooksAdult: reason == .nameMatch || reason == .flagAndNameMatch, saved: saved.draft)
    }

    /// The context a picture is drawn with: the fixture's source and switches, its network state and the stored values it gives.
    static func context(fixture: VodSourceManagerFixture, sourceID: UUID) -> VodSourceSettingsContext? {
        guard let source = (fixture.sources + fixture.hidden).first(where: { $0.id == sourceID }) else { return nil }
        let features = fixture.resolvedFeatures
        let reason = fixture.hiddenReasons[sourceID]
        return VodSourceSettingsContext(
            name: source.name, host: source.hostDisplay, origin: shownOrigin(source.origin, features: features),
            restrictsRoutes: source.publicNetworkOnly, sections: .make(features), networkState: fixture.settingsNetworkState,
            globalPages: 8, adultFilterActive: features.adultFilterActive,
            nameLooksAdult: reason == .nameMatch || reason == .flagAndNameMatch, saved: draft(from: source))
    }

    /// The origin the page may say: an import or a subscription only while its switch is on (as the rows do).
    static func shownOrigin(_ origin: VodSourceOrigin, features f: VodSourceManagerFeatures) -> VodSourceOrigin {
        switch origin {
        case .manual: return .manual
        case .importedConfig: return f.importing ? origin : .manual
        case .feed: return f.importing && f.feeds ? origin : .manual
        }
    }

    /// The second line of the identity block: the host, then where the source came from.
    static func caption(_ context: VodSourceSettingsContext) -> String {
        switch context.origin {
        case .manual: return context.host
        case .importedConfig: return context.host + " · " + FL("从配置导入")
        case .feed: return context.host + " · " + FL("来自订阅")
        }
    }

    // MARK: Values of the pop-ups

    static let timeoutChoices: [Double] = [2, 3, 5, 8, 10, 15, 20, 30, 45, 60]
    static let pageChoices: [Int] = Array(1...20)

    /// Seconds written the way the language writes a number (a stored 2.5 is "2.5" in English and "2,5" in German).
    static func secondsText(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = FlayerL10n.locale
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        formatter.usesGroupingSeparator = false
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// 跟随默认, the list, and the stored value when it is none of the list.
    static func timeoutItems(saved: Double?, current: Double?) -> [(Double?, String)] {
        var values = timeoutChoices
        for extra in [saved, current].compactMap({ $0 }) where !values.contains(extra) { values.append(extra) }
        values.sort()
        return [(nil, FL("跟随默认（\(secondsText(VodCMSClient.defaultTimeout)) 秒）"))] + values.map { ($0, FL("\(secondsText($0)) 秒")) }
    }

    static func pageItems(globalPages: Int) -> [(Int?, String)] {
        [(nil, FL("跟随全局（\(globalPages) 页）"))] + pageChoices.map { ($0, FL("\($0) 页")) }
    }

    static var routeItems: [(VodSourceSettingsDraft.Route, String)] { [(.standard, FL("默认")), (.doh, FL("DoH")), (.proxy, FL("代理"))] }

    // MARK: Sentences

    static var searchNote: String { FL("只影响这个源的搜索与分类浏览；页数不会超过“每次搜索最多翻页”。") }
    static var routeNote: String { FL("代理只支持用 IP 地址写的 HTTP 或 HTTPS 代理；DoH 与代理只能选一种。通过代理时，域名由代理解析。") }
    static var importedNote: String { FL("从配置导入的源只能改 User-Agent。") }
    static var unreadableNote: String { FL("网络设置数据已损坏。请先在源列表顶部重置所有网络设置。") }
    static var sourceChangedNote: String { FL("源地址变了，原来的网络设置已暂停使用。检查下面的值后保存即可重新启用。") }
    static var importedRouteNote: String { FL("这个源是从配置导入的，不能使用 DoH 或代理。保存时只会保留 User-Agent。") }

    /// What the adult switch says under it: the filter's two states, and a second sentence when the name alone would hide the source.
    static func adultNote(_ context: VodSourceSettingsContext) -> String {
        let first = context.adultFilterActive
            ? FL("“显示成人内容”关闭时，成人源不参与搜索和播放，只出现在源列表底部的“已隐藏”里。")
            : FL("“显示成人内容”打开时，成人源照常参与搜索。")
        guard context.nameLooksAdult else { return first }
        let second = FL("这个源的名称像成人分类，即使不标记也会被隐藏；改名后会重新判断。")
        // Two sentences of one note: Chinese and Japanese write them without a space.
        switch FlayerL10n.current {
        case .zhHans, .zhHant, .ja: return first + second
        default: return first + " " + second
        }
    }

    static func partialSaveMessage(_ reason: String) -> String { FL("搜索与内容设置已保存，网络设置没有保存：\(verbatim: reason)") }
    static func savedSpoken(name: String) -> String { FL("已保存“\(verbatim: name)”的设置") }
    static func testSpoken(_ text: String) -> String { FL("测试结果：\(verbatim: text)") }

    // MARK: Network errors (spec 7.6)

    /// What a network-settings error says; nil for `.cancelled` (the user stopped it, nothing is shown).
    nonisolated static func networkErrorText(_ error: VodNetworkPolicyError) -> String? {
        switch error {
        case .disabled: return FL("“按源设置网络”已关闭。")
        case .unknownSource: return FL("这个源已不存在。")
        case .storage: return FL("无法保存设置。")
        case .unreadableSettings: return FL("网络设置数据已损坏，需要先重置。")
        case .sourceChanged: return FL("源地址变了，需要重新保存网络设置。")
        case .invalidUserAgent: return FL("User-Agent 只能用英文字母、数字和常见符号，不超过 256 个字符，首尾不能有空格。")
        case .invalidProxy: return FL("代理地址要写成 http://IP:端口 或 https://IP:端口，不能用域名，不能带用户名或路径。")
        case .invalidResolver: return FL("DoH 地址要以 https:// 开头并带路径；地址是域名时要填 DoH 服务器 IP，两处的 IP 要一致。")
        case .conflictingRoutes: return FL("DoH 与代理只能选一种。")
        case .importedRouteNotAllowed: return FL("从配置导入的源不能使用 DoH 或代理。")
        case .unsupportedRoute: return FL("不支持这种连接方式。")
        case .invalidTarget: return FL("这个源的地址不能经这种连接方式访问。")
        case .resolveFailed: return FL("DoH 没有解析出这个源的地址。")
        case .invalidDNSResponse: return FL("DoH 服务器返回的内容看不懂。")
        case .blockedAddress: return FL("解析出的是本机或内网地址，已拦截。")
        case .refusedRedirect: return FL("服务器把请求转到了不被允许的地址")
        case .httpFailure: return FL("服务器返回错误。")
        case .timeout: return FL("网络请求超时")
        case .tooLarge: return FL("下载内容超过允许的大小")
        case .transportUnavailable: return FL("这种连接方式现在不可用。")
        case .cancelled: return nil
        }
    }

    /// The row of the form that an error is written under; nil when the error is only for the status line or the test result.
    static func field(for error: VodNetworkPolicyError) -> VodSourceSettingsField? {
        switch error {
        case .invalidUserAgent: return .userAgent
        case .invalidProxy: return .proxy
        case .invalidResolver: return .resolver
        case .conflictingRoutes, .importedRouteNotAllowed, .unsupportedRoute: return .route
        default: return nil
        }
    }

    // MARK: Building and saving

    /// The policy the draft stands for; nil when it is empty. A source that is restricted to public addresses keeps its User-Agent only.
    /// Whitespace around the addresses is dropped; the User-Agent is handed over as typed (its edges are an error, spec 7.7).
    static func policy(from draft: VodSourceSettingsDraft, restrictsRoutes: Bool) throws -> VodSourceNetworkPolicy? {
        let userAgent: String? = draft.userAgent.isEmpty ? nil : draft.userAgent
        var resolver: String?, bootstrap: String?, proxy: String?
        if !restrictsRoutes {
            switch draft.route {
            case .standard: break
            case .doh:
                resolver = draft.resolver.trimmingCharacters(in: .whitespacesAndNewlines)
                let ip = draft.resolverBootstrapIP.trimmingCharacters(in: .whitespacesAndNewlines)
                bootstrap = ip.isEmpty ? nil : ip
            case .proxy:
                proxy = draft.proxy.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let built = try VodSourceNetworkPolicy(userAgent: userAgent, proxy: proxy, resolver: resolver, resolverBootstrapIP: bootstrap)
        return built.empty ? nil : built
    }

    /// 清除网络设置: User-Agent, the three addresses and the way of connecting. The search and content fields are not touched; only the
    /// draft changes, 保存 makes it count.
    static func cleared(_ draft: VodSourceSettingsDraft) -> VodSourceSettingsDraft {
        var next = draft
        next.userAgent = ""
        next.route = .standard
        next.resolver = ""; next.resolverBootstrapIP = ""; next.proxy = ""
        return next
    }

    /// What `configureSource` gets: a section that is not shown hands back the stored value, so that it is never overwritten.
    struct ConfigureArguments: Equatable {
        var timeout: Double?
        var pages: Int?
        var adult: Bool
    }

    static func configureArguments(draft: VodSourceSettingsDraft, saved: VodSourceSettingsDraft, sections: VodSourceSettingsSections) -> ConfigureArguments {
        ConfigureArguments(timeout: sections.search ? draft.timeout : saved.timeout, pages: sections.search ? draft.pages : saved.pages,
                           adult: sections.content ? draft.adult : saved.adult)
    }

    static func needsConfigure(draft: VodSourceSettingsDraft, saved: VodSourceSettingsDraft, sections: VodSourceSettingsSections) -> Bool {
        configureArguments(draft: draft, saved: saved, sections: sections)
            != ConfigureArguments(timeout: saved.timeout, pages: saved.pages, adult: saved.adult)
    }

    /// The fields of the network section that count for the way of connecting the draft has chosen.
    private static func networkFields(_ d: VodSourceSettingsDraft, restrictsRoutes: Bool) -> [String] {
        var fields = [d.userAgent]
        guard !restrictsRoutes else { return fields }
        switch d.route {
        case .standard: fields.append("standard")
        case .doh: fields += ["doh", d.resolver.trimmingCharacters(in: .whitespacesAndNewlines), d.resolverBootstrapIP.trimmingCharacters(in: .whitespacesAndNewlines)]
        case .proxy: fields += ["proxy", d.proxy.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        return fields
    }

    /// The network settings are written when the section is there and readable and either something changed or the stored record is a
    /// paused one (saving binds it to the current address, or drops its route).
    static func needsNetworkWrite(draft: VodSourceSettingsDraft, context: VodSourceSettingsContext) -> Bool {
        guard context.sections.network else { return false }
        switch context.networkState {
        case .unreadable: return false
        case .sourceChanged, .importedRoute: return true
        case .normal:
            return networkFields(draft, restrictsRoutes: context.restrictsRoutes) != networkFields(context.saved, restrictsRoutes: context.restrictsRoutes)
        }
    }

    static func canSave(draft: VodSourceSettingsDraft, context: VodSourceSettingsContext) -> Bool {
        needsConfigure(draft: draft, saved: context.saved, sections: context.sections) || needsNetworkWrite(draft: draft, context: context)
    }

    /// Whether the test button can start: the section is there, the network settings are readable and nothing runs.
    static func canTest(context: VodSourceSettingsContext, status: VodSourceSettingsStatus) -> Bool {
        context.sections.network && context.networkState != .unreadable && status.test != .testing && !status.isSaving
    }

    /// The page the form is in when the draft gives a refusal of the policy, as the status line says it.
    static func refusal(_ error: Error) -> (error: VodNetworkPolicyError?, text: String?) {
        if let policy = error as? VodNetworkPolicyError { return (policy, networkErrorText(policy)) }
        return (nil, FL("无法完成，请重试。"))
    }
}

// MARK: - The form

struct VodSourceSettingsActions {
    var save: () -> Void = {}
    var cancel: () -> Void = {}
    var test: () -> Void = {}
    var clear: () -> Void = {}
}

private struct VodSourceFieldWarningMotion: ViewModifier {
    let showsWarning: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsWarning)
    }
}

/// A column of outlined fields in the source manager or the per-source network card. The layout
/// decides once from the visible labels and minimum widths; editing cannot move the fields.
struct VodSourceNetworkFieldLayout: Layout {
    let labelWidth: CGFloat
    let fieldMinimum: CGFloat

    @MainActor init(route: VodSourceSettingsDraft.Route, locked: Bool) {
        var otherLabels: [String] = []
        if !locked {
            switch route {
            case .standard: break
            case .doh: otherLabels = [FL("DoH 地址"), FL("DoH 服务器 IP")]
            case .proxy: otherLabels = [FL("代理地址")]
            }
        }
        self.init(column: ([FL("User-Agent")] + otherLabels).map { ($0, "") })
    }

    /// An empty prompt uses the standard minimum. The two add fields reserve the longer hint together.
    @MainActor init(column: [(label: String, prompt: String)], labelFont: NSFont = .systemFont(ofSize: NSFont.systemFontSize)) {
        labelWidth = ceil(SettingsFieldRow.labelColumnWidth(label: column.first?.label ?? "", column: column.dropFirst().map { ($0.label, nil) }, font: labelFont))
        fieldMinimum = column.map { SettingsFieldRow.fieldMinimum(prompt: $0.prompt) }.max() ?? SettingsFieldRow.minimumFieldWidth
    }

    @MainActor func row(_ label: String, invalid: Bool = false, warning: String? = nil, @ViewBuilder input: () -> some View) -> some View {
        self {
            Text(label).flayerDisabledLabel().roomFormTitle().fixedSize(horizontal: false, vertical: true)
                .flayerLayoutProbe("vod.source.field.label.\(label)")
            input()
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .roomFormField()
                .overlay {
                    if invalid {
                        RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous)
                            .stroke(FlayerPalette.warning, lineWidth: 1.5).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(label)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .flayerLayoutProbe("vod.source.field.\(label)")
            if let warning {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerGlyph.xs))
                        .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                    Text(verbatim: warning).flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .flayerLayoutProbe("vod.source.warning.\(label)")
                .transition(.opacity)
            }
        }
        .modifier(VodSourceFieldWarningMotion(showsWarning: warning != nil))
    }

    func fieldLeading(available: CGFloat) -> CGFloat {
        let offset = labelWidth + FlayerSpace.md
        return available >= offset + fieldMinimum ? offset : 0
    }

    private func frames(_ subviews: Subviews, width: CGFloat?) -> [CGRect] {
        let ideal = labelWidth + FlayerSpace.md + fieldMinimum
        let available = max(0, width.flatMap { $0.isFinite ? $0 : nil } ?? ideal)
        let x = fieldLeading(available: available)
        let label = subviews[0].sizeThatFits(.init(width: x == 0 ? available : labelWidth, height: nil))
        let field = subviews[1].sizeThatFits(.init(width: available - x, height: nil))
        let middle = max(label.height, field.height) / 2
        let labelY = x == 0 ? 0 : middle - label.height / 2
        let fieldY = x == 0 ? label.height + FlayerSpace.xs : middle - field.height / 2
        let fieldRect = CGRect(x: x, y: fieldY, width: available - x, height: field.height)
        var result = [CGRect(x: 0, y: labelY, width: x == 0 ? available : labelWidth, height: label.height), fieldRect]
        if subviews.count > 2 {
            let warning = subviews[2].sizeThatFits(.init(width: fieldRect.width, height: nil))
            result.append(CGRect(x: x, y: fieldRect.maxY + FlayerSpace.xs, width: fieldRect.width, height: warning.height))
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let row = frames(subviews, width: proposal.width)
        return CGSize(width: row.map(\.maxX).max() ?? 0, height: row.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let row = frames(subviews, width: bounds.width)
        for (view, frame) in zip(subviews, row) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// S8: the form of the settings of one source. It draws what the context and the draft say; `VodSourceSettingsLive` does the work.
struct VodSourceSettingsForm: View {
    let context: VodSourceSettingsContext
    @Binding var draft: VodSourceSettingsDraft
    var status = VodSourceSettingsStatus()
    var actions = VodSourceSettingsActions()

    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// The first control of the page: the focus starts on it when the page opens (spec 9).
    private enum First: Hashable { case timeout, adult, userAgent }
    @FocusState private var focus: First?

    private var firstControl: First? {
        if context.sections.search { return .timeout }
        if context.sections.content { return .adult }
        if context.sections.network, context.networkState != .unreadable { return .userAgent }
        return nil
    }

    /// The status line says what the page does not say elsewhere: a refusal that has its own field is said under the field only.
    private var statusLine: String? {
        if let error = status.fieldError, VodSourceSettingsRules.field(for: error) != nil, status.message == errorText { return nil }
        return status.message
    }

    private var canSave: Bool { VodSourceSettingsRules.canSave(draft: draft, context: context) && !status.isSaving }
    private var routesLocked: Bool { context.restrictsRoutes }

    var body: some View {
        VodSourcePanelPage(title: VodSourceSettingsRules.pageTitle, status: statusLine) {
            identity
            if context.sections.search { searchSection }
            if context.sections.content { contentSection }
            if context.sections.network { networkSection }
        } footer: {
            VodSourceSubpageFooter {
                SettingsButton(FL("取消"), isCancel: true, action: actions.cancel).disabled(status.isSaving)
                SettingsButton(status.isSaving ? FL("正在保存…") : FL("保存"), prominent: true, isDefault: true, action: actions.save)
                    .disabled(!canSave)
            }
        }
        .autocorrectionDisabled()
        // The form has been laid out by the next turn of the run loop when the page has just appeared.
        .onAppear { DispatchQueue.main.async { focus = firstControl } }
        // A Return that confirms an input-method candidate must not also save.
        .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent, canSave { actions.save() } }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: draft.route)
        .onChange(of: status.fieldError) {
            if let error = status.fieldError, let text = VodSourceSettingsRules.networkErrorText(error) {
                AccessibilityNotification.Announcement(text).post()
            }
        }
    }

    // MARK: Sections

    private var identity: some View {
        Section {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(verbatim: context.name).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2)
                Text(verbatim: VodSourceSettingsRules.caption(context)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    private var searchSection: some View {
        Section(FL("搜索", context: "section")) {
            SettingsPickerRow(title: FL("单次超时"), selection: $draft.timeout,
                              items: VodSourceSettingsRules.timeoutItems(saved: context.saved.timeout, current: draft.timeout))
                .focused($focus, equals: .timeout)
            SettingsPickerRow(title: FL("最多翻页"), selection: $draft.pages,
                              items: VodSourceSettingsRules.pageItems(globalPages: context.globalPages))
            SettingsNote(text: VodSourceSettingsRules.searchNote)
        }
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    private var contentSection: some View {
        Section(FL("内容", context: "section")) {
            Toggle(FL("标为成人源"), isOn: $draft.adult)
                .focused($focus, equals: .adult)
            SettingsNote(text: VodSourceSettingsRules.adultNote(context))
        }
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    @ViewBuilder private var networkSection: some View {
        Section(FL("网络")) {
            if context.networkState == .unreadable {
                warning(VodSourceSettingsRules.unreadableNote)
            } else {
                networkFields
            }
        }
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    @ViewBuilder private var networkFields: some View {
        if context.networkState == .sourceChanged {
            FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: VodSourceSettingsRules.sourceChangedNote)
        }
        if context.networkState == .importedRoute {
            FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: VodSourceSettingsRules.importedRouteNote)
        }
        field(FL("User-Agent"), text: $draft.userAgent, prompt: FL("留空则用 Flayer 默认值"), kind: .userAgent)
            .focused($focus, equals: .userAgent)
        SettingsChoiceRow(label: FL("连接方式"), selection: $draft.route, items: VodSourceSettingsRules.routeItems) {
            Text(FL("连接方式"))
        }
        .disabled(routesLocked)
        .accessibilityHint(routesLocked ? VodSourceSettingsRules.importedNote : "")
        fieldError(.route)
        if !routesLocked {
            switch draft.route {
            case .standard: EmptyView()
            case .doh:
                field(FL("DoH 地址"), text: $draft.resolver, prompt: "https://dns.example.invalid/dns-query", kind: .resolver)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                field(FL("DoH 服务器 IP"), text: $draft.resolverBootstrapIP, prompt: FL("地址是域名时必填，如 192.0.2.1"), kind: nil)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            case .proxy:
                field(FL("代理地址"), text: $draft.proxy, prompt: "http://192.0.2.1:8080", kind: .proxy)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        if routesLocked { SettingsNote(text: VodSourceSettingsRules.importedNote) }
        SettingsNote(text: VodSourceSettingsRules.routeNote)
        actionsRow
    }

    /// A text field of the section, outlined and in the warning colour when the error of the page belongs to it, with the error under it.
    @ViewBuilder private func field(_ label: String, text: Binding<String>, prompt: String, kind: VodSourceSettingsField?) -> some View {
        let invalid = kind != nil && errorField == kind
        VodSourceNetworkFieldLayout(route: draft.route, locked: routesLocked).row(label, invalid: invalid) {
            TextField(label, text: text, prompt: Text(verbatim: prompt))
                .accessibilityValue(invalid ? (errorText ?? "") : "")
        }
        if let kind { fieldError(kind) }
    }

    @ViewBuilder private func fieldError(_ kind: VodSourceSettingsField) -> some View {
        if errorField == kind, let text = errorText { warning(text) }
    }

    private var errorField: VodSourceSettingsField? { status.fieldError.flatMap(VodSourceSettingsRules.field(for:)) }
    private var errorText: String? { status.fieldError.flatMap(VodSourceSettingsRules.networkErrorText) }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            Text(verbatim: text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var actionsRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: FlayerSpace.sm) {
                testControls
                Spacer(minLength: 0)
                clearButton
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                testControls
                clearButton
            }
        }
    }

    private var testControls: some View {
        HStack(alignment: .center, spacing: FlayerSpace.sm) {
            SettingsButton(status.test == .testing ? FL("正在测试…") : FL("测试连通"), action: actions.test)
                .disabled(!VodSourceSettingsRules.canTest(context: context, status: status))
                .fixedSize()
            testResult
        }
    }

    private var clearButton: some View {
        SettingsButton(FL("清除网络设置"), action: actions.clear)
            .disabled(status.isSaving || context.networkState == .unreadable)
            .fixedSize()
    }

    /// The last test as the row of the list shows it: the wait, or a glyph and the words.
    @ViewBuilder private var testResult: some View {
        if status.test == .testing {
            VodBusySpinner()
        } else if let text = status.test.text {
            HStack(spacing: FlayerSpace.xs) {
                if let symbol = status.test.symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(status.test.isFailure ? FlayerPalette.warning : FlayerPalette.success)
                        .accessibilityHidden(true)
                }
                Text(verbatim: text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(VodSourceSettingsRules.testSpoken(text))
        }
    }
}

// MARK: - Saving

/// What a save that did not go through says: the sentence of the status line, and the refusal of a field when there is one.
struct VodSourceSettingsFailure: Equatable {
    var fieldError: VodNetworkPolicyError?
    var message: String
}

@MainActor
enum VodSourceSettingsOperations {
    /// The order of spec 7.5: the policy is built first (a refusal writes nothing), then the search and content settings, then the
    /// network settings. nil when everything that had to be written was written.
    static func save(sourceID: UUID, draft: VodSourceSettingsDraft, context: VodSourceSettingsContext, store: VodStore) -> VodSourceSettingsFailure? {
        var policy: VodSourceNetworkPolicy?
        let writesNetwork = VodSourceSettingsRules.needsNetworkWrite(draft: draft, context: context)
        if writesNetwork {
            do { policy = try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: context.restrictsRoutes) } catch {
                let refusal = VodSourceSettingsRules.refusal(error)
                return VodSourceSettingsFailure(fieldError: refusal.error, message: refusal.text ?? FL("无法完成，请重试。"))
            }
        }
        var wroteSettings = false
        if VodSourceSettingsRules.needsConfigure(draft: draft, saved: context.saved, sections: context.sections) {
            let arguments = VodSourceSettingsRules.configureArguments(draft: draft, saved: context.saved, sections: context.sections)
            do {
                try store.configureSource(id: sourceID, timeout: arguments.timeout, maximumPages: arguments.pages, adult: arguments.adult)
                wroteSettings = true
            } catch {
                return VodSourceSettingsFailure(fieldError: nil, message: VodSourceManagerRules.supplyErrorText(error, context: .configure) ?? FL("无法完成，请重试。"))
            }
        }
        if writesNetwork {
            do {
                try store.preferencesProvider().setVodNetworkPolicy(sourceID: sourceID, policy: policy)
            } catch {
                let refusal = VodSourceSettingsRules.refusal(error)
                let reason = refusal.text ?? FL("无法保存设置。")
                return VodSourceSettingsFailure(fieldError: refusal.error, message: wroteSettings ? VodSourceSettingsRules.partialSaveMessage(reason) : reason)
            }
        }
        return nil
    }
}

// MARK: - With the store

/// S8 with its calls: the draft is kept here, the stored values and the switches are read at every draw, a test and a save go to the store.
struct VodSourceSettingsLive: View {
    let session: FlayerSession
    let sourceID: UUID
    var fixture: VodSourceManagerFixture? = nil
    var host = VodSourceSubpageHost()

    /// nil: nothing edited yet, the page shows the stored values.
    @StateObject private var edited = FlayerLocal<VodSourceSettingsDraft?>(nil)
    @StateObject private var status = FlayerLocal(VodSourceSettingsStatus())
    @StateObject private var testTask = FlayerLocal<Task<Void, Never>?>(nil)

    private var context: VodSourceSettingsContext? {
        if let fixture { return VodSourceSettingsRules.context(fixture: fixture, sourceID: sourceID) }
        return VodSourceSettingsRules.context(store: session.vod, sourceID: sourceID)
    }

    var body: some View {
        if let context {
            VodSourceSettingsForm(
                context: context,
                draft: Binding(get: { fixture?.settingsDraft ?? edited.value ?? context.saved },
                               set: { if fixture == nil { edited.value = $0; invalidateDraftTestAndRefusal() } }),
                status: fixture?.settingsStatus ?? status.value,
                actions: fixture == nil ? actions(context) : VodSourceSettingsActions())
                .onDisappear { testTask.value?.cancel() }
        } else {
            // The source was deleted (in another window): the page has nothing left to set.
            Color.clear.onAppear { host.leave() }
        }
    }

    private func actions(_ context: VodSourceSettingsContext) -> VodSourceSettingsActions {
        var actions = VodSourceSettingsActions()
        actions.save = { save(context) }
        actions.cancel = { testTask.value?.cancel(); host.leave() }
        actions.test = { test(context) }
        actions.clear = {
            edited.value = VodSourceSettingsRules.cleared(edited.value ?? context.saved)
            invalidateDraftTestAndRefusal()
        }
        return actions
    }

    /// An edit takes back the refusal and any previous or running connectivity test for the old text.
    private func invalidateDraftTestAndRefusal() {
        testTask.value?.cancel()
        testTask.value = nil
        VodSourceSettingsRules.invalidateAfterEdit(&status.value)
    }

    private func clearRefusal() {
        status.value.fieldError = nil
        status.value.message = nil
    }

    private func test(_ context: VodSourceSettingsContext) {
        let draft = edited.value ?? context.saved
        guard VodSourceSettingsRules.canTest(context: context, status: status.value) else { return }
        let policy: VodSourceNetworkPolicy
        do { policy = try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: context.restrictsRoutes) ?? VodSourceNetworkPolicy() } catch {
            let refusal = VodSourceSettingsRules.refusal(error)
            status.value.fieldError = refusal.error
            status.value.message = refusal.text
            return
        }
        clearRefusal()
        status.value.test = .testing
        let store = session.vod, id = sourceID
        testTask.value = Task { @MainActor in
            let report = await store.testSource(id: id, draftPolicy: policy)
            guard !Task.isCancelled else { return }
            switch report {
            case .success(let result): status.value.test = VodSourceOutcome(.finished(result))
            case .failure(let error): status.value.test = VodSourceOutcome(nil, policyError: error)
            }
            testTask.value = nil
        }
    }

    private func save(_ context: VodSourceSettingsContext) {
        let draft = edited.value ?? context.saved
        guard VodSourceSettingsRules.canSave(draft: draft, context: context), !status.value.isSaving else { return }
        status.value.isSaving = true
        defer { status.value.isSaving = false }
        if let failure = VodSourceSettingsOperations.save(sourceID: sourceID, draft: draft, context: context, store: session.vod) {
            status.value.fieldError = failure.fieldError
            status.value.message = failure.message
            return
        }
        AccessibilityNotification.Announcement(VodSourceSettingsRules.savedSpoken(name: context.name)).post()
        host.leave()
    }
}
