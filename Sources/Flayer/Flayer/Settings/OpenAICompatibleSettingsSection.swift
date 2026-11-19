import SwiftUI

/// The state behind the 设置 › 字幕翻译 › OpenAI 兼容接口 section. The address, the model name and the preset id live in the
/// preferences (`OpenAICompatiblePreferences`); the key lives in the Keychain only, and this object never holds it after it was saved:
/// while a key is stored the field shows a row of dots that stand for it. The key belongs to the origin of the address it was typed
/// for (`OpenAICompatiblePreferences.keyAccount(forBaseURL:)`): another address has its own, so a key never travels to a host it was
/// not entered for.
@MainActor
final class OpenAICompatibleSettingsModel: ObservableObject {
    enum Test: Equatable { case idle, running, succeeded, failed(String) }

    /// What the secure field shows while a key is stored. It is never sent anywhere and never saved.
    static let storedMask = String(repeating: "•", count: 16)

    @Published private(set) var baseURL: String
    @Published private(set) var model: String
    @Published private(set) var preset: String
    @Published var keyText: String
    @Published private(set) var keyStored: Bool
    @Published var test: Test

    private let defaults: UserDefaults
    private let persists: Bool
    /// Where the key of the current address is looked up when the address changes; nil in snapshots.
    private let keys: FlayerTranslationController?

    /// `persists: false` is for the snapshot: the values are shown but written nowhere.
    init(defaults: UserDefaults = .standard, persists: Bool = true, keys: FlayerTranslationController? = nil, baseURL: String? = nil, model: String? = nil,
         preset: String? = nil, keyStored: Bool = false, test: Test = .idle) {
        self.defaults = defaults
        self.persists = persists
        self.keys = keys
        self.baseURL = baseURL ?? defaults.string(forKey: OpenAICompatiblePreferences.baseURLKey) ?? ""
        self.model = model ?? defaults.string(forKey: OpenAICompatiblePreferences.modelKey) ?? ""
        self.preset = preset ?? defaults.string(forKey: OpenAICompatiblePreferences.presetKey) ?? OpenAICompatiblePresets.customID
        self.keyStored = keyStored
        self.keyText = keyStored ? Self.storedMask : ""
        self.test = test
    }

    var currentPreset: OpenAICompatiblePresets.Preset { OpenAICompatiblePresets.preset(id: preset) }

    /// Choosing a preset fills the address (not for 自定义, which keeps what was typed).
    func choosePreset(_ id: String) {
        preset = id
        let chosen = OpenAICompatiblePresets.preset(id: id)
        if !chosen.baseURL.isEmpty { baseURL = chosen.baseURL }
        test = .idle
        addressChanged()
        save()
    }

    /// Editing the address switches the preset to the one that has that address, or to 自定义.
    func setBaseURL(_ text: String) {
        baseURL = text
        preset = OpenAICompatiblePresets.presetID(forBaseURL: text)
        test = .idle
        addressChanged()
        save()
    }

    /// The Keychain account of the key of the current address; nil while the address is not usable (no key can be kept for it).
    var keyAccount: String? { OpenAICompatiblePreferences.keyAccount(forBaseURL: baseURL) }

    /// The address changed: what was typed into the key field was meant for the old one and is dropped, and the field shows what is
    /// stored for the new one (dots when that origin has a key, else empty). Nothing typed for one address is ever saved for another.
    private func addressChanged() {
        guard persists, !FlayerUITestEnvironment.requested else { return }
        let account = keyAccount
        keyStored = account.map { keys?.hasOpenAICompatibleKey(account: $0) ?? false } ?? false
        keyText = keyStored ? Self.storedMask : ""
    }

    func setModel(_ text: String) {
        model = text
        test = .idle
        save()
    }

    /// Reads whether a key is stored, without reading the key into this object.
    func refreshKey(service: FlayerTranslationController) {
        guard persists, !FlayerUITestEnvironment.requested else { return }
        keyStored = keyAccount.map { service.hasOpenAICompatibleKey(account: $0) } ?? false
        keyText = keyStored ? Self.storedMask : ""
    }

    /// Saves what was typed to the Keychain: a new key replaces the old one, an empty field removes it, the dots leave it alone.
    func commitKey(service: FlayerTranslationController) {
        guard persists, !FlayerUITestEnvironment.requested else { return }
        guard let account = keyAccount else { keyText = ""; keyStored = false; return }
        var text = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typing into the dots would save the dots as a key: what follows them is the new key, and a key that still holds a dot
        // is not a key (a real one never does).
        if text != Self.storedMask, text.hasPrefix(Self.storedMask) { text = String(text.dropFirst(Self.storedMask.count)) }
        if text.contains("•") { keyText = keyStored ? Self.storedMask : ""; return }
        if text == Self.storedMask || (text.isEmpty && !keyStored) { return }
        do {
            try service.saveOpenAICompatibleKey(text.isEmpty ? nil : text, account: account)
            keyStored = !text.isEmpty
            keyText = keyStored ? Self.storedMask : ""
        } catch {
            test = .failed(FlayerTranslationController.flayerError(error).message)
        }
    }

    /// Sends the fixed short sentence and shows the outcome. The subtitle text of the player is never involved.
    func runTest(service: FlayerTranslationController) {
        guard persists else { return }
        guard !FlayerUITestEnvironment.requested else { test = .failed(FL("GUI 隔离验收尚未配置真实服务凭据")); return }
        commitKey(service: service)
        let configuration: OpenAICompatibleConfiguration
        do { configuration = try OpenAICompatibleConfiguration(baseURL: baseURL, model: model) }
        catch { test = .failed(Self.shown(error)); return }
        test = .running
        Task { @MainActor in
            do {
                try await service.testOpenAICompatible(configuration)
                test = .succeeded
            } catch { test = .failed(Self.shown(error)) }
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
                                 prompt: addressPrompt, column: column, outlined: true)
                SettingsFieldRow(label: keyLabel, text: $state.keyText, isSecure: true, column: column, outlined: true)
                SettingsFieldRow(label: modelLabel, text: Binding(get: { state.model }, set: { state.setModel($0) }),
                                 prompt: modelPrompt, column: column, outlined: true)
            }
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(FL("测试连接")) { state.runTest(service: service) }
                    .disabled(state.test == .running || state.baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
                if state.test == .running { ProgressView().controlSize(.small) }
            }
            switch state.test {
            case .succeeded:
                FlayerStatusNotice(symbol: "checkmark.circle.fill", tint: FlayerPalette.success, text: FL("连接正常"))
            case .failed(let message):
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: message)
            case .idle, .running:
                EmptyView()
            }
            // Always shown, never folded into an info button: it says that the text leaves this Mac.
            Text(FL("翻译时，字幕文本会发送到你填写的接口。API Key 保存在钥匙串里，不会写入配置文件或日志。")).settingsCaption()
                .fixedSize(horizontal: false, vertical: true)
        }
        .onSubmit { state.commitKey(service: service) }
        .onAppear { state.refreshKey(service: service) }
        .onDisappear { state.commitKey(service: service) }
    }
}
