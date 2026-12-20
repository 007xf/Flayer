import SwiftUI

/// Only presentation facts go in the fixture; there is no password, credential, client or service URL object here.
struct VodPanSouSettingsFixture {
    var saved = ""
    var draft: String?
    var invalid = false
    var authenticatedService: Bool?
    var tested = false
    var authState: VodPanSouAuthState?
    var failure: String?
    var username = ""
}

enum VodPanSouSettingsRules {
    enum AuthArea: Equatable {
        case hidden, notRequired, signedOut, signedIn(Date?)
    }

    static func area(saved: Bool, required: Bool?, auth: VodPanSouAuthState?) -> AuthArea {
        guard saved else { return .hidden }
        if auth == .notRequired || required == false { return .notRequired }
        switch auth {
        case .signedIn(let expiry): return .signedIn(expiry)
        case .signedOut: return .signedOut
        case .notRequired: return .notRequired
        case nil: return required == true ? .signedOut : .hidden
        }
    }

    static func showsFields(_ preferences: FlayerPreferences) -> Bool {
        preferences.allowsVod(.panSou)
    }

    static func expiryDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .long, time: .omitted, locale: FlayerL10n.locale))
    }

    @MainActor static func refreshAuthWarning(_ connection: VodPanSouConnection) async -> String? {
        // The session keeps action errors for the page that owns them. A new form must not
        // reclassify one as a credential read failure.
        let previousError = connection.lastError
        await connection.refreshAuthState()
        return previousError == nil ? connection.lastError?.errorDescription : nil
    }

    static func canSave(_ draft: String, saved: String) -> Bool {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != saved
    }

    static func testText(_ authenticationEnabled: Bool?, auth: VodPanSouAuthState? = nil) -> String {
        if authenticationEnabled == false || auth == .notRequired { return FL("连接正常。这个服务不需要登录。") }
        if authenticationEnabled == true { return FL("连接正常。这个服务需要登录，请在下面填写用户名和密码。") }
        return FL("连接正常。")
    }

    static func signInError(_ error: VodPanSouError) -> String {
        switch error {
        case .unauthenticated, .forbidden: return FL("PanSou 没有接受这组用户名和密码。")
        case .invalidInput: return FL("请填写用户名和密码。")
        default: return error.errorDescription ?? FL("无法连接服务")
        }
    }

    static func submit(composing: Bool, enabled: Bool, action: () -> Void) {
        guard !composing, enabled else { return }
        action()
    }

    @MainActor static func signIn(password: FlayerLocal<String>,
                                  submit: (String) async throws -> Void) async rethrows {
        defer { password.value = "" }
        try await submit(password.value)
    }
}

struct VodPanSouSettingsSection: View {
    let session: FlayerSession
    var fixture: VodSettingsFixture? = nil
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var failed = FlayerLocal(false)

    var body: some View {
        let p = fixture?.preferences ?? FlayerPreferencesStore.shared.value
        if p.vodEnabled, let row = VodFeatureSettingsRules.rows.first(where: { $0.id == .vod(.panSou) }) {
            Section(FL("网盘资源")) {
                Toggle(isOn: Binding(get: { p.featureOptedIn(.panSou) }, set: setEnabled)) {
                    Text(row.title)
                    if let help = row.help { Text(help).settingsCaption() }
                }
                .accessibilityLabel(row.title)
                if failed.value || fixture?.failedRow == row.id {
                    FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning,
                                       text: VodFeatureSettingsRules.message(for: row.id))
                }
                if VodPanSouSettingsRules.showsFields(p) {
                    PanSouFields(session: session, fixture: fixture?.panSou)
                }
            }
            .id(VodSettingsAnchor.panSou)
        }
    }

    private func setEnabled(_ on: Bool) {
        guard fixture == nil, FlayerPreferencesStore.shared.value.vodEnabled else { return }
        do {
            try withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                try FlayerPreferencesStore.shared.setVodFeature(.panSou, enabled: on)
                failed.value = false
            }
        } catch { failed.value = true }
    }
}

/// The owner of both the sign-in and test operations is the session's one shared connection.
/// The request stamp is local to the fields: a caller in a discarded section cannot publish its result here.
private struct PanSouFields: View {
    typealias Rules = VodPanSouSettingsRules

    private enum Operation: Equatable { case test, signIn, signOut }
    private struct Request: Equatable {
        let operation: Operation
        let revision: Int
        let id = UUID()
    }
    private enum Field: Hashable { case username, password }

    let session: FlayerSession
    let fixture: VodPanSouSettingsFixture?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var address: FlayerLocal<String>
    @StateObject private var username: FlayerLocal<String>
    @StateObject private var password = FlayerLocal("")
    @StateObject private var request = FlayerLocal<Request?>(nil)
    @StateObject private var invalid = FlayerLocal(false)
    @StateObject private var error = FlayerLocal<String?>(nil)
    @StateObject private var authError = FlayerLocal<String?>(nil)
    @StateObject private var answer = FlayerLocal<String?>(nil)
    @FocusState private var focused: Field?

    init(session: FlayerSession, fixture: VodPanSouSettingsFixture?) {
        self.session = session
        self.fixture = fixture
        let initial = fixture.map { $0.draft ?? $0.saved } ?? FlayerPreferencesStore.shared.value.vodPanSouEndpoint?.baseURL.absoluteString ?? ""
        _address = StateObject(wrappedValue: FlayerLocal(initial))
        _username = StateObject(wrappedValue: FlayerLocal(fixture?.username ?? ""))
    }

    private var saved: String { fixture?.saved ?? FlayerPreferencesStore.shared.value.vodPanSouEndpoint?.baseURL.absoluteString ?? "" }
    private var revision: Int { fixture == nil ? FlayerPreferencesStore.shared.vodPanSouRevision : -1 }
    private var isolated: Bool { fixture == nil && FlayerUITestEnvironment.requested }
    private var configured: Bool { !saved.isEmpty && address.value.trimmingCharacters(in: .whitespacesAndNewlines) == saved }
    private var connection: VodPanSouConnection? {
        guard fixture == nil, !isolated, configured, Rules.showsFields(FlayerPreferencesStore.shared.value) else { return nil }
        return session.vodPanSou
    }

    private var busy: Bool { request.value != nil || (connection?.phase ?? .idle) != .idle }
    private var testing: Bool { request.value?.operation == .test || connection?.phase == .testing }
    private var signingIn: Bool { request.value?.operation == .signIn || connection?.phase == .signingIn }
    private var canSave: Bool { !busy && Rules.canSave(address.value, saved: saved) }
    private var canTest: Bool { !busy && configured && !isolated }
    private var canSignIn: Bool { canTest && !username.value.isEmpty && !password.value.isEmpty }
    private var area: Rules.AuthArea {
        Rules.area(saved: configured,
                   required: fixture?.authenticatedService ?? connection?.health?.authenticationEnabled,
                   auth: fixture?.authState ?? connection?.authState)
    }
    private var displayedFailure: String? {
        if let fixture { return fixture.invalid ? VodPanSouError.invalidEndpoint.errorDescription : fixture.failure }
        return error.value
    }
    private var displayedAnswer: String? {
        if let fixture { return fixture.tested ? Rules.testText(fixture.authenticatedService, auth: fixture.authState) : nil }
        return configured ? answer.value : nil
    }

    var body: some View {
        Group {
            VodSettingsIndent { endpointFields }
            if isolated {
                VodSettingsIndent {
                    SettingsUnsupportedRow(title: FL("PanSou 登录"), note: FL("GUI 隔离验收不读取或写入真实服务凭据"))
                }
            } else if area != .hidden {
                VodSettingsIndent { authentication }
            }
            if let message = authError.value, configured {
                VodSettingsIndent { warning(message) }
            }
        }
        .task(id: revision) { await refresh(revision) }
        .task(id: request.value) {
            if let pending = request.value { await perform(pending) }
        }
        .onChange(of: saved) { old, new in
            if address.value == old { address.value = new }
            if request.value?.revision != revision { clearTransient() }
        }
        .onDisappear { clearTransient() }
    }

    private var endpointFields: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            SettingsFieldRow(label: FL("PanSou 服务地址"), text: Binding(get: { address.value }, set: { text in
                guard !busy else { return }
                address.value = text
                clearTransient()
            }), prompt: "https://pansou.example.com", outlined: true, isInvalid: fixture?.invalid ?? invalid.value) // l10n-ignore
            .disabled(busy)
            .onSubmit {
                guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                Rules.submit(composing: false, enabled: canSave) { save(clear: false) }
            }
            Text(FL("填写你自己部署的 PanSou 服务地址。只支持 HTTPS；本机上的服务可以用 http://127.0.0.1。")).settingsCaption()
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(FL("保存")) { save(clear: false) }.disabled(!canSave)
                SettingsButton(testing ? FL("正在测试…") : FL("测试连通")) { start(.test) }.disabled(!canTest)
                if !saved.isEmpty { SettingsButton(FL("清除地址")) { save(clear: true) }.disabled(busy) }
            }
            if let message = displayedFailure { warning(message) }
            else if let message = displayedAnswer {
                FlayerStatusNotice(symbol: "checkmark.circle.fill", tint: FlayerPalette.success, text: message)
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: displayedFailure ?? displayedAnswer)
    }

    private func warning(_ text: String) -> some View {
        FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: text)
    }

    @ViewBuilder private var authentication: some View {
        let title = FL("PanSou 登录")
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            switch area {
            case .hidden:
                EmptyView()
            case .notRequired:
                LabeledContent(title, value: FL("无需登录"))
            case .signedIn(let expiry):
                LabeledContent(title, value: FL("已登录"))
                if let expiry {
                    let date = Rules.expiryDate(expiry)
                    Text(FL("有效期至 \(date)")).settingsCaption()
                }
                SettingsButton(FL("退出登录")) { start(.signOut) }.disabled(busy)
            case .signedOut:
                LabeledContent(title, value: FL("未登录"))
                credentials
            }
        }
    }

    private var credentials: some View {
        let column: [(label: String, prompt: String?)] = [(FL("用户名"), nil), (FL("密码"), nil)]
        return VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            SettingsFieldRow(label: FL("用户名"), text: $username.value, column: column)
                .focused($focused, equals: .username)
                .onSubmit {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    focused = .password
                }
            SettingsFieldRow(label: FL("密码"), text: $password.value, isSecure: true, column: column)
                .focused($focused, equals: .password)
                .onSubmit {
                    guard !FlayerInputOwnership.composingForCurrentEvent else { return }
                    Rules.submit(composing: false, enabled: canSignIn) { start(.signIn) }
                }
            SettingsButton(signingIn ? FL("正在登录…") : FL("登录")) { start(.signIn) }.disabled(!canSignIn)
            Text(FL("用户名和密码只发送给这个 PanSou 服务。Flayer 不保存密码，只把服务返回的凭据存在钥匙串里。")).settingsCaption()
        }
        .disabled(busy)
    }

    private func clearTransient() {
        request.value = nil
        invalid.value = false
        error.value = nil
        authError.value = nil
        answer.value = nil
        username.value = ""
        password.value = ""
        focused = nil
    }

    private func save(clear: Bool) {
        guard fixture == nil, !busy, clear ? !saved.isEmpty : canSave else { return }
        let store = FlayerPreferencesStore.shared
        guard store.value.allowsVod(.panSou) else { return }
        let text = address.value.trimmingCharacters(in: .whitespacesAndNewlines)
        clearTransient()
        do {
            try store.setVodPanSouEndpoint(clear ? nil : text)
            address.value = saved
            if !clear && !isolated { start(.test) }
        } catch VodPanSouError.invalidEndpoint {
            invalid.value = true
            self.error.value = VodPanSouError.invalidEndpoint.errorDescription
        } catch {
            self.error.value = VodFeatureSettingsRules.message(for: .vod(.panSou))
        }
    }

    private func start(_ operation: Operation) {
        guard canTest, connection != nil else { return }
        if operation == .signIn && !canSignIn { return }
        error.value = nil
        authError.value = nil
        answer.value = nil
        request.value = Request(operation: operation, revision: revision)
    }

    private func refresh(_ stamp: Int) async {
        guard !Task.isCancelled, stamp == revision, request.value == nil, let connection else { return }
        let newWarning = await Rules.refreshAuthWarning(connection)
        guard !Task.isCancelled, stamp == revision, request.value == nil, configured else { return }
        authError.value = newWarning
    }

    private func perform(_ pending: Request) async {
        guard !Task.isCancelled, request.value == pending, pending.revision == revision, let connection else { return }
        defer { if request.value == pending { request.value = nil } }
        func current() -> Bool {
            !Task.isCancelled && request.value == pending && revision == pending.revision && configured &&
                FlayerPreferencesStore.shared.value.allowsVod(.panSou)
        }
        do {
            switch pending.operation {
            case .test:
                await connection.test()
                guard current() else { return }
                if let failure = connection.lastError {
                    self.error.value = failure.errorDescription
                } else if let health = connection.health {
                    answer.value = Rules.testText(health.authenticationEnabled, auth: connection.authState)
                }
                if let message = error.value ?? answer.value { AccessibilityNotification.Announcement(message).post() }
            case .signIn:
                let user = username.value
                try await Rules.signIn(password: password) { secret in
                    try await connection.signIn(username: user, password: secret)
                }
                guard current() else { return }
                if let failure = connection.lastError { throw failure }
                if case .signedIn = connection.authState {
                    AccessibilityNotification.Announcement(FL("已登录 PanSou")).post()
                }
            case .signOut:
                try await connection.signOut()
                guard current() else { return }
                if let failure = connection.lastError { throw failure }
            }
        } catch {
            guard current() else { return }
            let failure = (error as? VodPanSouError) ?? .network
            let message = pending.operation == .signIn ? Rules.signInError(failure) : failure.errorDescription
            authError.value = message
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }
}
