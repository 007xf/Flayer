import AppKit
import SwiftUI

// Render surfaces for Settings › 网络 › 网络视频缓存 (spec 5.6).
// Every fixture injects a fake usage provider so no real cache folder is ever read.

extension FlayerRenderSurfaces {
    private static let networkSettingsSize = CGSize(width: 860, height: 620)

    /// Default network pane fixture (spec 5.6): enabled, 3.2 GiB used of 8 GiB cap (40.0 %), 14 videos.
    static let networkDefaultUsedBytes: Int64 = Int64((3.2 * Double(RemoteCacheSettingsDisplay.gib)).rounded())
    /// Full network cache fixture (spec 5.6): 7.9 GiB used of 8 GiB cap (98.75 %), 18 videos.
    static let networkFullUsedBytes: Int64 = Int64((7.9 * Double(RemoteCacheSettingsDisplay.gib)).rounded())

    static var networkDefaultCacheFixture: RemoteCacheSettingsEnvironment {
        .standIn(enabled: true, capacityBytes: 8 * RemoteCacheSettingsDisplay.gib, usage: .used(bytes: networkDefaultUsedBytes, videos: 14))
    }

    private static func networkCacheSurface(
        _ name: String,
        environment: RemoteCacheSettingsEnvironment,
        note: String
    ) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: networkSettingsSize) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: networkSettingsSize) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .pane(.network)
                    state.networkCacheFixture = environment
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append("Fake usage provider injected; no real cache folder was read.")
            built.notes.append(note)
            return built
        }
    }

    static let networkCacheGroup: [FlayerRenderSurface] = [
        networkCacheSurface(
            "settings-network-cache-empty",
            environment: .standIn(enabled: true, capacityBytes: 8 * RemoteCacheSettingsDisplay.gib, usage: .empty),
            note: "Network video cache enabled, 8 GB cap, nothing cached (no progress bar, clear button disabled)."
        ),
        networkCacheSurface(
            "settings-network-cache-off",
            environment: .standIn(enabled: false, capacityBytes: 8 * RemoteCacheSettingsDisplay.gib, usage: .empty),
            note: "Network video cache disabled, 8 GB cap disabled, empty usage, clear button disabled."
        ),
        networkCacheSurface(
            "settings-network-cache-full",
            environment: .standIn(enabled: true, capacityBytes: 8 * RemoteCacheSettingsDisplay.gib, usage: .used(bytes: networkFullUsedBytes, videos: 18)),
            note: "Network video cache enabled, 7.9 GiB used of 8 GiB cap (98.75 %) across 18 videos."
        ),
        .init(name: "settings-network-drive-frames", group: "settings", size: CGSize(width: 640, height: 520)) { env in
            env.fixture.apply(.playing)
            FlayerPreferencesStore.shared.value.webDAVServers = [
                FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/")!, userName: "fixture"),
            ]
            let content = Form { NASSettingsSection() }.formStyle(.grouped)
            var built = FlayerRenderBuilt(view: env.host(content))
            built.size = CGSize(width: 640, height: 520)
            built.titled = true
            built.title = FL("Flayer 设置")
            built.notes.append("The NAS / cloud-drive section of the Network pane with one fixture WebDAV drive so the per-drive frame-reading switch and its cache/scope note are visible.")
            return built
        },
    ]
}
