import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let openAISize = CGSize(width: 640, height: 560)

    /// The 字幕翻译 pane's engine row and the OpenAI 兼容接口 section, as the pane builds them, with the section's model seeded.
    /// Nothing is read from or written to the Keychain or the preferences: the model does not persist and `keyStored` stands for a key.
    private static func openAISettings(_ name: String, model: @escaping @MainActor () -> OpenAICompatibleSettingsModel, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: openAISize) { env in
            env.fixture.apply(.playing)
            let seeded = model()
            let content = Form {
                Section(FL("默认")) {
                    SettingsPickerRow(title: FL("翻译引擎"), selection: .constant("openAICompatible"), items: [
                        ("apple", FL("Apple 翻译（本机，离线）")),
                        ("deepLX", FL("DeepLX（自建或第三方服务）")),
                        ("openAICompatible", FL("OpenAI 兼容接口")),
                    ])
                }
                OpenAICompatibleSettingsSection(session: env.session, model: seeded)
            }
            .formStyle(.grouped)
            var built = FlayerRenderBuilt(view: env.host(content))
            built.size = openAISize
            built.titled = true
            built.title = FL("Flayer 设置")
            built.notes.append("The engine row and the OpenAI-compatible section of the subtitle-translation pane. The model is seeded and does not persist; a stored key is shown as dots, none is read.")
            built.notes.append(note)
            return built
        }
    }

    private static let openAIFixtureModels = ["deepseek-chat", "deepseek-reasoner", "example-large", "example-small"]

    static let aiTranslator: [FlayerRenderSurface] = [
        openAISettings("settings-translation-openai-empty", model: { OpenAICompatibleSettingsModel(persists: false) },
                       note: "Nothing entered: the preset is Custom, the fields show their placeholders."),
        openAISettings("settings-translation-openai-filled", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://api.deepseek.com", model: "deepseek-chat", preset: "deepseek", keyStored: true)
        }, note: "DeepSeek chosen, a key stored (dots), a model name entered."),
        openAISettings("settings-translation-openai-test-ok", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://api.deepseek.com", model: "deepseek-chat", preset: "deepseek", keyStored: true, test: .succeeded)
        }, note: "The connection test succeeded."),
        openAISettings("settings-translation-openai-test-failed", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://api.deepseek.com", model: "deepseek-chta", preset: "deepseek", keyStored: true,
                                          test: .failed(OpenAICompatibleFailure.modelNotFound.humanMessage))
        }, note: "The connection test failed: the model name is not known to the service."),
        openAISettings("settings-translation-openai-models-loaded", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://models.example.invalid/v1", model: "deepseek-chat", preset: "custom", keyStored: true,
                                          modelList: .loaded(openAIFixtureModels))
        }, note: "The model list was loaded: the pop-up (chevrons) and the refresh button sit at the model field; the line under it counts the models. The pop-up holds \(openAIFixtureModels.joined(separator: ", ")); a menu cannot be opened offscreen."),
        openAISettings("settings-translation-openai-models-loading", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://models.example.invalid/v1", model: "", preset: "custom", keyStored: true, modelList: .loading)
        }, note: "The list is being fetched: a spinner replaces the refresh symbol, the line under the field says so."),
        openAISettings("settings-translation-openai-models-unsupported", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://models.example.invalid/v1", model: "local-model", preset: "custom", keyStored: true,
                                          modelList: .unsupported)
        }, note: "The endpoint has no models route: the model name stays free text and the line under it says so."),
        openAISettings("settings-translation-openai-model-not-in-list", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://models.example.invalid/v1", model: "deepseek-chta", preset: "custom", keyStored: true,
                                          modelList: .loaded(openAIFixtureModels))
        }, note: "A typed model the loaded list does not contain: the line under the field says the endpoint does not have it; nothing is blocked."),
        openAISettings("settings-translation-openai-models-failed", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://models.example.invalid/v1", model: "", preset: "custom", keyStored: true,
                                          modelList: .failed(OpenAICompatibleFailure.authentication.humanMessage))
        }, note: "Loading the list failed with a refused key: the back end's sentence in the result-line style under the model field."),
        openAISettings("settings-translation-openai-test-model-missing", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://models.example.invalid/v1", model: "deepseek-chta", preset: "custom", keyStored: true,
                                          test: .failed(OpenAICompatibleFailure.modelNotFound.humanMessage), modelList: .loaded(openAIFixtureModels))
        }, note: "The test failed because the endpoint does not have the model; the check also brought the endpoint's list, which fills the pop-up."),
        openAISettings("settings-translation-openai-keychain-denied", model: {
            OpenAICompatibleSettingsModel(persists: false, baseURL: "https://api.deepseek.com", model: "deepseek-chat", preset: "deepseek", keyStored: true, keyAccessDenied: true)
        }, note: "The Keychain refused the stored key in this session: the notice under the fields and the Save button that retries next to Test Connection."),
        .init(name: "overlay-translate-openai", group: "overlay", usesWindowSize: true, overVideo: true) { env in
            // The sheet opens with the third engine chosen and a configured service; both are read once or only for this picture.
            TranslateSheet.snapshotEngine.set(.openAICompatible)
            OpenAICompatiblePreferences.snapshotSummary = "DeepSeek · deepseek-chat"
            return mainStage(env, .playing) { $0.ui.overlay = .translate }
        },
    ]
}
