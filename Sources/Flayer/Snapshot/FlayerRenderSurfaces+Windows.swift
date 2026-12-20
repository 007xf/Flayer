import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    /// A window the way the app builds its settings and utility windows, captured with its title bar.
    static func titledWindow<Content: View>(_ env: FlayerRenderEnv, title: String, size: CGSize, hidesTitle: Bool = false, @ViewBuilder _ content: () -> Content) -> FlayerRenderBuilt {
        env.fixture.apply(.playing)
        var built = FlayerRenderBuilt(view: env.host(content()))
        built.size = size
        built.titled = true
        built.title = title
        built.hidesTitle = hidesTitle
        return built
    }

    private static func settings(_ pane: FlayerSettingsPane) -> FlayerRenderSurface {
        .init(name: "settings-" + pane.rawValue, group: "settings", size: CGSize(width: 860, height: 620)) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: CGSize(width: 860, height: 620)) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .pane(pane)
                    // The audio pane never reads this machine's devices or the stored memory: a neutral stand-in (lead decision 5).
                    if pane == .audio { state.audioFixture = .standIn() }
                    // The network pane never reads a real cache folder: a fake usage provider (spec 5.6).
                    if pane == .network { state.networkCacheFixture = Self.networkDefaultCacheFixture }
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append("System Form, sidebar and controls are drawn by AppKit/SwiftUI offscreen; the toolbar and sidebar translucency are not captured.")
            return built
        }
    }

    private static func utility<Content: View>(_ name: String, title: String, size: CGSize, @ViewBuilder _ content: @escaping @MainActor (FlayerSession) -> Content) -> FlayerRenderSurface {
        .init(name: name, group: "panel", size: size) { env in
            // The utility window draws its own title and hides the system one (`FlayerUtilityWindows.present`).
            titledWindow(env, title: title, size: size, hidesTitle: true) { content(env.session).tint(FlayerPalette.accent).flayerTextScaleRoot() }
        }
    }

    /// The live browser's own window content (its real hosting views), with the toolbar optionally in its loading or focus state.
    static func liveBrowser(_ name: String, loadProgress: Double? = nil, ringedControl: Int? = nil, address: String = "", loadError: String? = nil, note: String? = nil,
                            recents: [String] = [], allPlatformsExpanded: Bool? = nil) -> FlayerRenderSurface {
        .init(name: name, group: "window", size: CGSize(width: 1180, height: 780)) { env in
            env.fixture.apply(.playing)
            let controller = LiveBrowserWindowController.makeForSnapshot(session: env.session)
            controller.prepareSnapshot(loadProgress: loadProgress, ringedControl: ringedControl, address: address, loadError: loadError,
                                       recents: recents, allPlatformsExpanded: allPlatformsExpanded)
            guard let content = controller.window?.contentView else { throw FlayerRenderUI.RenderError(description: "live browser has no content view") }
            controller.window?.contentView = nil
            var built = FlayerRenderBuilt(view: content)
            built.size = CGSize(width: 1180, height: 780)
            built.titled = true
            built.title = FL("Flayer 直播浏览器")
            built.hidesTitle = true  // the real window sets `titleVisibility = .hidden`
            built.notes.append("The browser's own hosting views cannot take the snapshot environment; the accessibility overrides reach them through the process-wide override that is the environment default.")
            built.notes.append("The toolbar background is a system bar material, drawn flat offscreen.")
            if let note { built.notes.append(note) }
            return built
        }
    }

    static let windows: [FlayerRenderSurface] = FlayerSettingsPane.allCases.map(settings) + networkCacheGroup + audioSettingsGroup + accounts + settingsGroup + settingsHelp + keySettings + [
        utility("panel-online-subtitles", title: FL("在线字幕"), size: FlayerMetrics.utilityOnlineSubtitlesSize) { FlayerOnlineSubtitlePanel(session: $0) },
        utility("panel-dandanplay", title: FL("弹弹play 弹幕"), size: FlayerMetrics.utilityDandanplaySize) { FlayerDandanplayPanel(session: $0) },
        liveBrowser("live-browser-start"),
        // R39: the 常用 group (four recent platforms, set directly), folded and opened.
        liveBrowser("live-browser-start-recents", note: "Four recent platforms in the Frequent group; the All Platforms row is folded (the default while there are recents).",
                    recents: ["huya", "bilibili", "twitch", "youtube"]),
        liveBrowser("live-browser-start-recents-expanded", note: "The same page with the All Platforms row opened.",
                    recents: ["huya", "bilibili", "twitch", "youtube"], allPlatformsExpanded: true),
        liveBrowser("live-browser-loading", loadProgress: 0.4, address: "https://live.bilibili.com/21452505",
                    note: "The page area is the start page standing in for a loading web page (a web view draws nothing offscreen); the 40 % progress is set directly."),
        liveBrowser("live-browser-error", address: "https://live.example.invalid/room/1234", loadError: FL("找不到这个网站"),
                    note: "The error card over the page area after a failed load; the toolbar keeps the address that failed."),
        liveBrowser("live-browser-focus-keyboard", ringedControl: 2, address: "https://live.bilibili.com/",
                    note: "Keyboard navigation: the ring is on the third toolbar control. An offscreen window has no real keyboard focus, so the ring is driven through the tracker state the real focus sets."),
        liveBrowser("live-browser-focus-pointer", address: "https://live.bilibili.com/",
                    note: "The same window after a click or at open: a control may hold focus, no ring is drawn (the tracker's keyboard-navigation state is off)."),
    ]

    /// One reading panel of each kind over a pure white picture (R4): the drive browser, quick search, the palette, an in-window sheet
    /// and the inspector. They are measured at 4.5:1 for primary and secondary text; the pictures show what the measurement saw.
    static let overWhite: [FlayerRenderSurface] = [
        .init(name: "white-drive-browser", group: "white", usesWindowSize: true, fixedFrame: .white) { env in
            driveOverlayStage(env) { driveWebDAVFolder($0) }
        },
        .init(name: "white-quick-search", group: "white", usesWindowSize: true, fixedFrame: .white) { env in
            mainStage(env, .playing, recents: true) { $0.ui.overlay = .quickSearch(.files) }
        },
        .init(name: "white-palette", group: "white", usesWindowSize: true, fixedFrame: .white) { env in
            mainStage(env, .playing, recents: true) { $0.ui.overlay = .palette }
        },
        .init(name: "white-sheet", group: "white", usesWindowSize: true, fixedFrame: .white) { env in
            mainStage(env, .playing) { $0.ui.overlay = .translate }
        },
        .init(name: "white-inspector", group: "white", usesWindowSize: true, fixedFrame: .white) { env in
            mainStage(env, .playing, recents: true) { $0.ui.inspectorVisible = true; $0.ui.inspectorTab = .subtitles }
        },
    ]
}
