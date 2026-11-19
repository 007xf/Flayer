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

    private static func nasStage(_ env: FlayerRenderEnv, seed: (NASBrowserState) -> Void) -> FlayerRenderBuilt {
        env.fixture.apply(.playing)
        fixtureAccounts()
        let session = env.session
        let nas = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: session.controller.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, deviceID: "fixture") }, probe: { _ in throw CancellationError() }, dismiss: {})
        let state = NASBrowserState(environment: nas)
        seed(state)
        let root = FlayerCanvasView(frame: NSRect(origin: .zero, size: env.size))
        root.showsMedia = true
        pin(videoLayer(env), in: root)
        let overlay = ZStack {
            Color.black.opacity(0.35)
            NASBrowserView(session: session, state: state)
        }
        .flayerFamilyRoot(.onVideo)
        .flayerTextScaleRoot()
        pin(env.host(overlay), in: root)
        var built = FlayerRenderBuilt(view: root)
        built.configureWindow = { FlayerWindowController.configureWindow($0, showsMedia: true) }
        built.notes.append("Fixture servers, shares and files; no network or mounted volume was used.")
        return built
    }

    private static func fixtureAccounts() {
        var prefs = FlayerPreferences()
        prefs.smbShares = [FlayerSMBShare(name: "Media (NAS)", url: URL(string: "smb://nas.local/media")!)]
        prefs.webDAVServers = [FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/")!, userName: "fixture")]
        prefs.mediaServers = [MediaServerAccount(kind: .jellyfin, name: "Living room", baseURL: URL(string: "http://jelly.local:8096")!, userName: "fixture")]
        FlayerPreferencesStore.shared.value = prefs
    }

    private static func entries(_ items: [(String, NetworkShareEntry.Kind, Int64?)]) -> [NetworkShareEntry] {
        items.map { NetworkShareEntry(url: URL(string: "https://dav.example.com/Movies/" + $0.0.replacingOccurrences(of: " ", with: "%20"))!, name: $0.0, kind: $0.1, size: $0.2, modified: nil) }
    }

    private static func serverItems(_ names: [(String, Int?, Double?)]) -> [MediaServerItem] {
        names.enumerated().compactMap { index, entry in
            var json: [String: Any] = ["Id": "item\(index)", "Name": entry.0, "Type": "Movie", "IsFolder": false, "RunTimeTicks": Int64(7_200 * 10_000_000)]
            if let year = entry.1 { json["ProductionYear"] = year }
            if let resume = entry.2 { json["UserData"] = ["PlaybackPositionTicks": Int64(resume * 10_000_000), "Played": false] }
            guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
            return try? JSONDecoder().decode(MediaServerItem.self, from: data)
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

    static let windows: [FlayerRenderSurface] = FlayerSettingsPane.allCases.map(settings) + audioSettingsGroup + accounts + settingsGroup + settingsHelp + [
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
        .init(name: "nas-empty", group: "browser", usesWindowSize: true, overVideo: true) { env in
            return nasStage(env) { $0.seedForSnapshot(selection: nil) }
        },
        .init(name: "nas-webdav-files", group: "browser", usesWindowSize: true, overVideo: true) { env in
            return nasStage(env) {
                let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
                $0.seedForSnapshot(selection: .drive(server.driveID), path: [.init(title: "Home WebDAV", target: .library(nil)), .init(title: "Movies", target: .folder(URL(string: "https://dav.example.com/Movies/")!))],
                                   files: entries([("Documentaries", .folder, nil), ("Alpine Trail 4K.mkv", .media, 8_400_000_000), ("Deep Sea S01E03.mp4", .media, 1_900_000_000),
                                                   ("Deep Sea S01E03.zh.srt", .subtitle, 62_000), ("Lecture 12.mp4", .media, 640_000_000)]),
                                   driveRows: [.init(id: server.driveID, title: "Home WebDAV", availability: .ready)], footnote: FlayerRenderFixture.itemCountFootnote(4))
            }
        },
        .init(name: "nas-media-server", group: "browser", usesWindowSize: true, overVideo: true) { env in
            let items = serverItems([("Northern Lights", 2019, nil), ("The Long Harbor", 2021, nil), ("Paper Moons", 2016, nil), ("Quiet Valley", 2023, nil),
                                     ("Midnight Express", 2012, nil), ("Glass Garden", 2020, nil), ("Slow River", 2018, nil), ("Winter Light", 2022, nil)])
            let resume = serverItems([("Northern Lights", 2019, 2400), ("Quiet Valley", 2023, 900)])
            var posters: [String: NSImage] = [:]
            for (index, item) in (items + resume).enumerated() { posters[item.id] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 200, height: 300)) }
            return nasStage(env) {
                let account = FlayerPreferencesStore.shared.value.mediaServers[0]
                $0.seedForSnapshot(selection: .server(account.id), path: [.init(title: "Living room", target: .library(nil)), .init(title: "Movies", target: .library("movies"))],
                                   items: items, resume: resume, totalItems: 8, posters: posters)
            }
        },
        .init(name: "nas-add-webdav", group: "browser", usesWindowSize: true, overVideo: true) { env in
            return nasStage(env) { $0.seedForSnapshot(selection: nil, form: .webdav) }
        },
        .init(name: "nas-add-server", group: "browser", usesWindowSize: true, overVideo: true) { env in
            return nasStage(env) { $0.seedForSnapshot(selection: nil, form: .server) }
        },
    ]

    /// One reading panel of each kind over a pure white picture (R4): the drive browser, quick search, the palette, an in-window sheet
    /// and the inspector. They are measured at 4.5:1 for primary and secondary text; the pictures show what the measurement saw.
    static let overWhite: [FlayerRenderSurface] = [
        .init(name: "white-drive-browser", group: "white", usesWindowSize: true, fixedFrame: .white) { env in
            nasStage(env) {
                let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
                $0.seedForSnapshot(selection: .drive(server.driveID), path: [.init(title: "Home WebDAV", target: .library(nil)), .init(title: "Movies", target: .folder(URL(string: "https://dav.example.com/Movies/")!))],
                                   files: entries([("Documentaries", .folder, nil), ("Alpine Trail 4K.mkv", .media, 8_400_000_000), ("Deep Sea S01E03.mp4", .media, 1_900_000_000),
                                                   ("Deep Sea S01E03.zh.srt", .subtitle, 62_000), ("Lecture 12.mp4", .media, 640_000_000)]),
                                   driveRows: [.init(id: server.driveID, title: "Home WebDAV", availability: .ready)], footnote: FlayerRenderFixture.itemCountFootnote(4))
            }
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
