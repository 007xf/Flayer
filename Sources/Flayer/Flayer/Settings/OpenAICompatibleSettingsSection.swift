import SwiftUI

protocol OpenAICompatibleSettingsDefaults {
    func string(forKey key: String) -> String?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: OpenAICompatibleSettingsDefaults {}

/// The state behind the 设置 › 字幕翻译 › OpenAI 兼容接口 section. The address, the model name and the preset id live in the
/// preferences (`OpenAICompatiblePreferences`); the key lives in the Keychain only, and this object never holds it after it was saved:
/// while a key is stored the field shows a row of dots that stand for it. The key belongs to the origin of the address it was typed
/// for (`OpenAICompatiblePreferences.keyAccount(forBaseURL:)`): another address has its own, so a key never travels to a host it was
/// not entered for.
@MainActor
final class OpenAICompatibleSettingsModel: ObservableObject {
    enum Test: Equatable { case idle, running, succeeded, failed(String) }

    /// The models the entered address offers. `idle`: nothing asked yet for this address and key. `failed` carries the back end's own
    /// sentence (wrong key, endpoint not found, rate limited, offline, ...), already shown the way the test result is.
    enum ModelList: Equatable {
        case idle, loading
        case loaded([String])
        /// The address has no models route (HTTP 404 or 405): a normal answer, the model name is typed by hand.
        case unsupported
        case failed(String)
    }

    /// The secondary line under the model field.
    enum ModelNote: Equatable {
        case loading, unsupported, emptyList, notInList, count(Int)
        case failed(String)
    }

    /// What the secure field shows while a key is stored. It is never sent anywhere and never saved.
    static let storedMask = String(repeating: "•", count: 16)

    @Published private(set) var baseURL: String
    @Published private(set) var model: String
    @Published private(set) var preset: String
    @Published var keyText: String
    @Published private(set) var keyStored: Bool
    @Published private(set) var keyAccessDenied = false
    @Published var test: Test
    @Published private(set) var modelList: ModelList

    private let defaults: any OpenAICompatibleSettingsDefaults
    /// The transport of the model list and of the test (tests inject a stub session; nil: the translator's own).
    private let session: URLSession?
    /// Counts address and key changes and list requests: a list answer that was asked for before the latest one is dropped.
    private var epoch = 0
    /// Counts the connection tests and the edits that make a running test's answer stale. It is separate from `epoch`: asking for a
    /// list while a test runs must not swallow the test's answer.
    private var testEpoch = 0
    /// Stands in for the list request (tests that must hold an answer back); nil: the translator's own request.
    private let listModels: (@MainActor (String) async throws -> OpenAICompatibleModelListing)?
    /// The suggestion taken for an empty model field (tests); nil: the chosen service's `defaultModelID`.
    private let suggestedModel: String?
    private var listTask: Task<Void, Never>?
    private var testTask: Task<Void, Never>?
    private let persists: Bool
    /// Where the key of the current address is looked up when the address changes; nil in snapshots.
    private let keys: FlayerTranslationController?

    /// `persists: false` is for the snapshot: the values are shown but written nowhere.
    init(defaults: any OpenAICompatibleSettingsDefaults = UserDefaults.standard, persists: Bool = true, keys: FlayerTranslationController? = nil, session: URLSession? = nil,
         baseURL: String? = nil, model: String? = nil, preset: String? = nil, keyStored: Bool = false, keyAccessDenied: Bool = false, test: Test = .idle,
         modelList: ModelList = .idle, listModels: (@MainActor (String) async throws -> OpenAICompatibleModelListing)? = nil,
         suggestedModel: String? = nil) {
        self.listModels = listModels
        self.suggestedModel = suggestedModel
        self.defaults = defaults
        self.session = session
        self.modelList = modelList
        self.persists = persists
        self.keys = keys
        self.baseURL = baseURL ?? defaults.string(forKey: OpenAICompatiblePreferences.baseURLKey) ?? ""
        self.model = model ?? defaults.string(forKey: OpenAICompatiblePreferences.modelKey) ?? ""
        self.preset = preset ?? defaults.string(forKey: OpenAICompatiblePreferences.presetKey) ?? OpenAICompatiblePresets.customID
        self.keyStored = keyStored
        self.keyAccessDenied = keyAccessDenied
        self.keyText = keyStored ? Self.storedMask : ""
        self.test = test
    }

    var currentPreset: OpenAICompatiblePresets.Preset { OpenAICompatiblePresets.preset(id: preset) }

    /// Choosing a preset fills the address (not for 自定义, which keeps what was typed).
    func choosePreset(_ id: String) {
        preset = id
        let chosen = OpenAICompatiblePresets.preset(id: id)
        if !chosen.baseURL.isEmpty { baseURL = chosen.baseURL }
        resetTest()
        addressChanged()
        save()
        // A service chosen from the menu is one decision, not a keystroke: its models are asked for at once.
        if let keys, autoLoadsModels { refreshModels(service: keys) }
    }

    /// Editing the address switches the preset to the one that has that address, or to 自定义.
    func setBaseURL(_ text: String) {
        baseURL = text
        preset = OpenAICompatiblePresets.presetID(forBaseURL: text)
        resetTest()
        addressChanged()
        save()
    }

    /// Forgets a test that is running or shown: what it answered was about an address or model that has been edited since.
    private func resetTest() {
        testEpoch += 1
        testTask?.cancel()
        test = .idle
    }

    // MARK: Model list

    /// Whether a list is asked for without the user pressing the refresh button: the address is usable and a key is stored
    /// (or the service needs none).
    var autoLoadsModels: Bool { keyAccount != nil && !keyAccessDenied && (keyStored || currentPreset.keyOptional) }

    /// Asks the address for its models (one GET). A newer change of the address or key drops the answer of an older request.
    func refreshModels(service: FlayerTranslationController) {
        guard persists, !FlayerUITestEnvironment.requested else { return }
        listTask?.cancel()
        epoch += 1
        let mine = epoch
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, keyAccount != nil else { modelList = .idle; return }
        modelList = .loading
        listTask = Task { @MainActor [session] in
            do {
                let listing: OpenAICompatibleModelListing
                if let listModels { listing = try await listModels(address) }
                else { listing = try await service.listOpenAICompatibleModels(baseURL: address, session: session) }
                guard mine == epoch else { return }
                refreshKeyAccess(service: service)
                applyListing(listing)
            } catch is CancellationError {
                if mine == epoch { modelList = .idle }
            } catch {
                guard mine == epoch else { return }
                refreshKeyAccess(service: service)
                modelList = .failed(Self.shown(error))
            }
        }
    }

    /// Waits for the connection test that is running (tests).
    func waitForTest() async { await testTask?.value }

    /// Waits for the request that is running (tests).
    func waitForModelList() async { await listTask?.value }

    /// Drops the request that is running; nothing is shown for it.
    func cancelModelList() {
        // The cancelled task stays referenced so that a test can wait until it has really ended (its late answer is dropped by `epoch`).
        listTask?.cancel()
        epoch += 1
        if modelList == .loading { modelList = .idle }
    }

    /// First display, and Return in a field: asks for the list when none was asked for this address and key and the section may do so
    /// by itself.
    func loadModelsIfNeeded(service: FlayerTranslationController) {
        guard modelList == .idle, autoLoadsModels else { return }
        refreshModels(service: service)
    }

    private func applyListing(_ listing: OpenAICompatibleModelListing) {
        switch listing {
        case .unsupported:
            modelList = .unsupported
        case .available(let ids):
            modelList = .loaded(ids)
            // An empty model field takes the service's suggestion, but only a model the list really has.
            if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let suggestion = suggestedModel ?? currentPreset.defaultModelID, ids.contains(suggestion) {
                model = suggestion
                save()
            }
        }
    }

    /// The models to offer in the pop-up (empty unless a list is loaded).
    var offeredModels: [String] {
        if case .loaded(let ids) = modelList { return ids }
        return []
    }

    var modelNote: ModelNote? {
        switch modelList {
        case .idle: return nil
        case .loading: return .loading
        case .unsupported: return .unsupported
        case .failed(let message): return .failed(message)
        case .loaded(let ids):
            if ids.isEmpty { return .emptyList }
            let typed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty, !ids.contains(typed) else { return .count(ids.count) }
            // A failed test that says the same thing is shown right under: not said twice.
            if case .failed(let message) = test, message == OpenAICompatibleFailure.modelNotFound.humanMessage { return nil }
            return .notInList
        }
    }

    /// The Keychain account of the key of the current address; nil while the address is not usable (no key can be kept for it).
    var keyAccount: String? { OpenAICompatiblePreferences.keyAccount(forBaseURL: baseURL) }

    var keychainDenialMessage: String? {
        keyAccessDenied ? FlayerTranslationController.openAICompatibleKeychainDenialMessage : nil
    }

    /// A failure line that only repeats the Keychain notice (shown once, under the fields) is left out.
    func repeatsKeychainDenial(_ message: String) -> Bool {
        guard let denial = keychainDenialMessage else { return false }
        return message.hasPrefix(denial)
    }

    private func refreshKeyAccess(service: FlayerTranslationController?) {
        keyAccessDenied = keyAccount.map { service?.openAICompatibleKeyAccessDenied(account: $0) ?? false } ?? false
    }

    /// The address changed: what was typed into the key field was meant for the old one and is dropped, and the field shows what is
    /// stored for the new one (dots when that origin has a key, else empty). Nothing typed for one address is ever saved for another.
    private func addressChanged() {
        guard persists, !FlayerUITestEnvironment.requested else { return }
        cancelModelList()
        modelList = .idle
        let account = keyAccount
        keyStored = account.map { keys?.hasOpenAICompatibleKey(account: $0) ?? false } ?? false
        refreshKeyAccess(service: keys)
        keyText = keyStored ? Self.storedMask : ""
    }

    func setModel(_ text: String) {
        model = text
        resetTest()
        save()
    }

    /// Reads whether a key is stored, without reading the key into this object.
    func refreshKey(service: FlayerTranslationController) {
        guard persists, !FlayerUITestEnvironment.requested else { return }
        keyStored = keyAccount.map { service.hasOpenAICompatibleKey(account: $0) } ?? false
        refreshKeyAccess(service: service)
        keyText = keyStored ? Self.storedMask : ""
    }

    /// Saves what was typed to the Keychain: a new key replaces the old one, an empty field removes it, the dots leave it alone.
    @discardableResult
    func commitKey(service: FlayerTranslationController, retryAfterDenial: Bool = false) -> Bool {
        guard persists, !FlayerUITestEnvironment.requested else { return false }
        guard let account = keyAccount else { keyText = ""; keyStored = false; keyAccessDenied = false; return false }
        if retryAfterDenial, keyAccessDenied || service.openAICompatibleKeyAccessDenied(account: account) {
            service.retryOpenAICompatibleKeyAccess(account: account)
            refreshKeyAccess(service: service)
            cancelModelList()
            modelList = .idle
            resetTest()
        }
        var text = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typing into the dots would save the dots as a key: what follows them is the new key, and a key that still holds a dot
        // is not a key (a real one never does).
        if text != Self.storedMask, text.hasPrefix(Self.storedMask) { text = String(text.dropFirst(Self.storedMask.count)) }
        if text.contains("•") { keyText = keyStored ? Self.storedMask : ""; return false }
        if text == Self.storedMask || (text.isEmpty && !keyStored) { return false }
        do {
            try service.saveOpenAICompatibleKey(text.isEmpty ? nil : text, account: account)
            refreshKeyAccess(service: service)
            keyStored = !text.isEmpty
            keyText = keyStored ? Self.storedMask : ""
            // Another key can see other models, and the old answer was given to the old one.
            cancelModelList()
            modelList = .idle
            resetTest()
            return true
        } catch {
            let message = FlayerTranslationController.flayerError(error).message
            keyAccessDenied = message == FlayerTranslationController.openAICompatibleKeychainDenialMessage
            test = .failed(message)
            return false
        }
    }

    /// Sends the fixed short sentence and shows the outcome. The subtitle text of the player is never involved.
    func runTest(service: FlayerTranslationController) {
        guard persists else { return }
        guard !FlayerUITestEnvironment.requested else { test = .failed(FL("GUI 隔离验收尚未配置真实服务凭据")); return }
        // 测试 is an explicit retry after a Keychain denial (the notice says so); the check itself clears the denial again.
        commitKey(service: service, retryAfterDenial: true)
        let configuration: OpenAICompatibleConfiguration
        do { configuration = try OpenAICompatibleConfiguration(baseURL: baseURL, model: model) }
        catch { test = .failed(Self.shown(error)); return }
        test = .running
        testEpoch += 1
        let mine = testEpoch
        testTask = Task { @MainActor [session] in
            let result = await service.checkOpenAICompatibleConnection(configuration, session: session)
            guard mine == testEpoch else { return }
            refreshKeyAccess(service: service)
            switch result {
            case .succeeded:
                test = .succeeded
            case .failed(let failure, let available):
                // A model the endpoint does not have comes with the models it does have: they go into the pop-up.
                if !available.isEmpty { modelList = .loaded(available) }
                test = .failed(Self.shown(failure))
            }
        }
    }

    /// The failure as the notice shows it: the one human sentence, and for a reply nobody recognised the HTTP status after it
    /// ("… (HTTP 418)"). Nothing else of the reply is shown.
    static func shown(_ error: Error) -> String {
        let failure = FlayerTranslationController.flayerError(error)
        return failure.detail.map { failure.message + " (" + $0 + ")" } ?? failure.message
    }

    private func save() {
        guard persists else { return }
        defaults.set(baseURL, forKey: OpenAICompatiblePreferences.baseURLKey)
        defaults.set(model, forKey: OpenAICompatiblePreferences.modelKey)
        defaults.set(preset, forKey: OpenAICompatiblePreferences.presetKey)
    }
}

/// 设置 › 字幕翻译 › OpenAI 兼容接口: the service popup, the address, the key, the model name, the connection test and the note that
/// says where the subtitle text goes. One section of the pane's grouped form.
struct OpenAICompatibleSettingsSection: View {
    let session: FlayerSession
    @StateObject private var state: OpenAICompatibleSettingsModel

    init(session: FlayerSession, model: OpenAICompatibleSettingsModel? = nil) {
        self.session = session
        _state = StateObject(wrappedValue: model ?? OpenAICompatibleSettingsModel(keys: session.controller.translationService))
    }

    private var service: FlayerTranslationController { session.controller.translationService }

    var body: some View {
        let addressLabel = FL("接口地址"), keyLabel = "API Key", modelLabel = FL("模型名")
        let addressPrompt = "https://api.example.com/v1"
        let modelPrompt = FL("例如 \(state.currentPreset.exampleModel)")
        let column: [(label: String, prompt: String?)] = [(addressLabel, addressPrompt), (keyLabel, nil), (modelLabel, modelPrompt)]
        Section(FL("OpenAI 兼容接口")) {
            FlayerArrangementGroup {
                SettingsPickerRow(title: FL("服务"), selection: Binding(get: { state.preset }, set: { state.choosePreset($0) }),
                                  items: OpenAICompatiblePresets.all.map { ($0.id, OpenAICompatiblePresets.displayName(id: $0.id)) })
                SettingsFieldRow(label: addressLabel, text: Binding(get: { state.baseURL }, set: { state.setBaseURL($0) }),
                                 prompt: addressPrompt, column: column, outlined: true, accessory: AnyView(controlsGap))
                SettingsFieldRow(label: keyLabel, text: $state.keyText, isSecure: true, column: column, outlined: true, accessory: AnyView(controlsGap))
                SettingsFieldRow(label: modelLabel, text: Binding(get: { state.model }, set: { state.setModel($0) }),
                                 prompt: modelPrompt, column: column, outlined: true, accessory: AnyView(modelControls))
            }
            // The Keychain refused the key for this session: say so, and offer the explicit retry the sentence names.
            if let denial = state.keychainDenialMessage {
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: denial)
            }
            modelNoteView
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                if state.keyAccessDenied {
                    SettingsButton(FL("保存")) {
                        state.commitKey(service: service, retryAfterDenial: true)
                        state.loadModelsIfNeeded(service: service)
                    }
                }
                SettingsButton(FL("测试连接")) { state.runTest(service: service) }
                    .disabled(state.test == .running || state.baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
                if state.test == .running { ProgressView().controlSize(.small) }
            }
            switch state.test {
            case .succeeded:
                FlayerStatusNotice(symbol: "checkmark.circle.fill", tint: FlayerPalette.success, text: FL("连接正常"))
            case .failed(let message):
                if !state.repeatsKeychainDenial(message) {
                    FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: message)
                }
            case .idle, .running:
                EmptyView()
            }
            // Always shown, never folded into an info button: it says that the text leaves this Mac.
            Text(FL("翻译时，字幕文本会发送到你填写的接口。API Key 保存在钥匙串里，不会写入配置文件或日志。")).settingsCaption()
                .fixedSize(horizontal: false, vertical: true)
        }
        // The address and the key are committed here (Return, leaving the section), never per keystroke; a committed change that
        // left no list for the address asks for one.
        .onSubmit {
            guard !FlayerInputOwnership.composingForCurrentEvent else { return }
            state.commitKey(service: service)
            state.loadModelsIfNeeded(service: service)
        }
        .onAppear {
            state.refreshKey(service: service)
            state.loadModelsIfNeeded(service: service)
        }
        .onDisappear {
            state.commitKey(service: service)
            state.cancelModelList()
        }
    }

    /// The pop-up of the models the address offers (only while a list is loaded) and the button that asks for them. The field stays
    /// free text: some endpoints do not list their models.
    private static let controlsWidth: CGFloat = 52

    /// Keeps the three fields at one width: the address and key rows leave the room the model row's controls take.
    private var controlsGap: some View {
        Color.clear.frame(width: Self.controlsWidth, height: 1).accessibilityHidden(true)
    }

    @ViewBuilder private var modelControls: some View {
        HStack(spacing: FlayerSpace.xs) {
            if !state.offeredModels.isEmpty {
                Menu {
                    ForEach(state.offeredModels, id: \.self) { id in
                        Button {
                            state.setModel(id)
                        } label: {
                            if id == state.model.trimmingCharacters(in: .whitespacesAndNewlines) { Label(id, systemImage: "checkmark") } else { Text(verbatim: id) }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .tint(FlayerPalette.textSecondary)
                .help(FL("从列表选择模型"))
                .accessibilityLabel(FL("从列表选择模型"))
                .flayerLayoutProbe("openai.modelMenu")
            }
            Button {
                state.commitKey(service: service)
                state.refreshModels(service: service)
            } label: {
                if state.modelList == .loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .tint(FlayerPalette.textSecondary)
            .disabled(state.modelList == .loading || state.baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
            .help(FL("刷新模型列表"))
            .accessibilityLabel(FL("刷新模型列表"))
            .flayerLayoutProbe("openai.refreshModels")
        }
        .frame(width: Self.controlsWidth, alignment: .trailing)
    }

    /// The line under the model field: what the address answered about its models.
    @ViewBuilder private var modelNoteView: some View {
        switch state.modelNote {
        case .none:
            EmptyView()
        case .loading:
            Text(FL("正在获取模型列表…")).settingsCaption()
        case .count(let count):
            Text(FL("此端点提供 \(count) 个模型，可从列表选择，也可以直接输入。")).settingsCaption().fixedSize(horizontal: false, vertical: true)
        case .notInList:
            FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: FL("此端点没有这个模型。"))
        case .unsupported:
            Text(FL("此端点不提供模型列表，请直接填写模型名。")).settingsCaption().fixedSize(horizontal: false, vertical: true)
        case .emptyList:
            Text(FL("此端点返回的模型列表是空的，请直接填写模型名。")).settingsCaption().fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            if !state.repeatsKeychainDenial(message) {
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: message)
            }
        }
    }
}
