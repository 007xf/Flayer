import AppKit
import SwiftUI

/// An in-memory secret store for the snapshot only: the settings section is photographed with "a key saved" without any
/// secret store of the system being read or written.
private final class SnapshotCredentials: TranslationCredentialStoring {
    private var tokens: [String: String]
    init(_ tokens: [String: String] = [:]) { self.tokens = tokens }
    func token(for account: String) throws -> String? { tokens[account] }
    func setToken(_ token: String?, for account: String) throws { tokens[account] = token }
}

extension FlayerRenderSurfaces {
    private enum OnlineKey { case none, saved, builtIn, builtInFieldOpen }

    /// The 隐私 section of the 通用 pane with the online-poster rows, as the pane builds it.
    private static func onlinePosters(_ name: String, key: OnlineKey) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: CGSize(width: 640, height: 740)) { env in
            env.fixture.apply(.playing)
            // Placeholder values built here, so that no key-shaped literal is in the tree.
            let placeholder = String(repeating: "0123456789abcdef", count: 2)
            let store = SnapshotCredentials(key == .saved ? [MetadataKeyLookup.tmdbAccount: placeholder] : [:])
            let builtIn = (try? JSONSerialization.data(withJSONObject: ["format": 1, "tmdb": String(placeholder.reversed())])) ?? Data()
            let withBuiltIn = key == .builtIn || key == .builtInFieldOpen
            let resource: @Sendable () -> Data? = { withBuiltIn ? builtIn : nil }
            let keys = MetadataKeyLookup(store: MetadataCredentialStore(store), bundleResource: resource, isolated: false)
            let session = env.session
            let model = OnlinePosterSettingsModel(keys: keys)
            let content = Form {
                Section(FL("隐私")) {
                    Toggle(FL("记录播放历史与媒体库"), isOn: .constant(true))
                    SettingsNote(text: FL("关闭后不再写入新的历史记录和播放位置；已有记录可在「播放列表与媒体库」中清除。"))
                    OnlinePosterMatchingSection(session: session, model: model, startsRevealed: key == .builtInFieldOpen)
                }
            }
            .formStyle(.grouped)
            var built = FlayerRenderBuilt(view: env.host(content))
            built.size = CGSize(width: 640, height: 740)
            built.titled = true
            built.title = FL("Flayer 设置")
            built.notes.append("The privacy section of the general pane around the real online-poster rows; an in-memory store stands in for the Keychain, no request is made.")
            return built
        }
    }

    static let online: [FlayerRenderSurface] = [
        onlinePosters("settings-online-posters-no-key", key: .none),
        onlinePosters("settings-online-posters-tmdb-saved", key: .saved),
        onlinePosters("settings-online-posters-tmdb-builtin", key: .builtIn),
        onlinePosters("settings-online-posters-tmdb-builtin-field", key: .builtInFieldOpen),
    ]
}
