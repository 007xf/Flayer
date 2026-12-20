import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let sidebarSize = CGSize(width: 260, height: 660)
    private static let aboutSize = CGSize(width: FlayerMetrics.aboutWidth, height: 484)

    /// The settings window's own sidebar (search field and rows) on a flat stand-in for the sidebar material, which the offscreen
    /// capture cannot draw.
    private static func sidebar(_ name: String, search: String, selection: FlayerSettingsPage, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: sidebarSize) { env in
            env.fixture.apply(.playing)
            let state = FlayerSettingsState(session: env.session)
            state.selection = selection
            state.search = search
            let view = FlayerSettingsSidebar(state: state)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, FlayerSpace.xl)
                .background(FlayerSnapshotContext.standIn(.clear, family: .surface).base)
            var built = FlayerRenderBuilt(view: env.host(view))
            built.size = sidebarSize
            built.notes.append("Stand-in: the real sidebar view (search field and rows) on a flat tint instead of the window's sidebar material; the top margin stands for the title bar.")
            built.notes.append(note)
            return built
        }
    }

    private static func about() -> FlayerRenderSurface {
        .init(name: "about", group: "window", size: aboutSize) { env in
            // The real window takes the content's fitting size (`FlayerAboutWindowController`), so the picture does too (D8): a language
            // whose capsules stand in a column shows the window grown in height.
            let height = FlayerUtilityWindows.fittingHeight(of: FlayerAboutView().tint(FlayerPalette.accent), width: aboutSize.width) ?? aboutSize.height
            let size = CGSize(width: aboutSize.width, height: height)
            var built = titledWindow(env, title: FL("关于 Flayer"), size: size, hidesTitle: true) { FlayerAboutView().flayerTextScaleRoot() }
            built.notes.append("The About window's content. The real window has no visible title (the title bar is transparent) and is sized to its content; drawn at that fitting size.")
            return built
        }
    }

    private static func panelState<Content: View>(_ name: String, title: String, size: CGSize, note: String,
                                                  @ViewBuilder _ content: @escaping @MainActor (FlayerSession) -> Content) -> FlayerRenderSurface {
        .init(name: name, group: "panel", size: size) { env in
            // The same rule the real window opens by: the designed size, taller when this language's content needs it.
            let opening = FlayerUtilityWindows.openingSize(designed: size,
                                                           contentHeight: FlayerUtilityWindows.fittingHeight(of: content(env.session).tint(FlayerPalette.accent), width: size.width),
                                                           screenHeight: 920)
            var built = titledWindow(env, title: title, size: opening, hidesTitle: true) { content(env.session).tint(FlayerPalette.accent).flayerTextScaleRoot() }
            built.notes.append("State injected through the panel's snapshot initialiser; no key, network or keychain was used.")
            if opening.height > size.height {
                built.notes.append("Drawn at the height the window opens at when this state is its first content; a status that appears later does not resize an open window.")
            }
            built.notes.append(note)
            return built
        }
    }

    /// The result states are taller than the panel's window; the picture shows them whole.
    private static func resultsSize(_ base: CGSize, height: CGFloat) -> CGSize { CGSize(width: base.width, height: height) }

    private static let subtitleHits = [
        OnlineSubtitleHit(id: "1", language: "zh-cn", fileName: "Alpine.Trail.2023.1080p.zh-cn.srt", release: "Alpine.Trail.2023.1080p.WEB-DL", rating: 8.6,
                          downloads: 12480, format: "srt", downloadID: "d1"),
        OnlineSubtitleHit(id: "2", language: "en", fileName: "Alpine.Trail.2023.en.srt", release: "", rating: 7.9, downloads: 40213, format: "srt", downloadID: "d2"),
        OnlineSubtitleHit(id: "3", language: "zh-tw", fileName: "Alpine.Trail.2023.zh-tw.ass", release: "Alpine.Trail.2023.BluRay", rating: 8.1, downloads: 3302,
                          format: "ass", downloadID: "d3"),
    ]

    private static let danmakuCandidates = [
        DandanplayMatchCandidate(episodeID: 1, animeID: 10, animeTitle: "Frieren", episodeTitle: "Episode 1", type: "tvseries", shift: 0),
        DandanplayMatchCandidate(episodeID: 2, animeID: 10, animeTitle: "Frieren", episodeTitle: "Episode 2", type: "tvseries", shift: 0),
        DandanplayMatchCandidate(episodeID: 3, animeID: 11, animeTitle: "Frieren OVA", episodeTitle: "Special", type: "ova", shift: 0),
    ]

    static let settingsGroup: [FlayerRenderSurface] = [
        sidebar("settings-sidebar", search: "", selection: .pane(.video), note: "All sixteen rows, one selected (the 8 % fill, a semibold title and an accent icon); the search field is empty."),
        sidebar("settings-sidebar-search", search: "opensubtitles", selection: .pane(.subtitles), note: "The search \"opensubtitles\": only the matching pages are listed."),
        sidebar("settings-sidebar-empty", search: "zzzz", selection: .pane(.general), note: "A search without a match: the composed empty state."),
        about(),
        panelState("panel-online-subtitles-results", title: FL("在线字幕"), size: resultsSize(FlayerMetrics.utilityOnlineSubtitlesSize, height: 660), note: "A key is saved; three hits and a status line. Drawn in a window taller than the real one so that the whole content, notice included, is visible; the real window keeps its size and scrolls.") {
            FlayerOnlineSubtitlePanel(session: $0, snapshot: .init(hasKey: true, hits: subtitleHits, message: FL("已加载 \(subtitleHits[0].fileName)"), downloading: nil))
        },
        panelState("panel-online-subtitles-error", title: FL("在线字幕"), size: FlayerMetrics.utilityOnlineSubtitlesSize, note: "No key saved; a lost connection uses the live search's localized reason.") {
            let reason = OnlineSubtitleRules.failureReason(URLError(.networkConnectionLost))
            FlayerOnlineSubtitlePanel(session: $0, snapshot: .init(hasKey: false, message: FL("搜索失败：\(reason)"),
                                                                 currentFile: "星环战记 第 12 集.mkv"))  // l10n-ignore: sample filename
        },
        panelState("panel-dandanplay-results", title: FL("弹弹play 弹幕"), size: resultsSize(FlayerMetrics.utilityDandanplaySize, height: 740), note: "Credentials saved, a name search with three candidates, one selected. Drawn in a window taller than the real one so that the whole content, notice included, is visible; the real window keeps its size and scrolls.") {
            FlayerDandanplayPanel(session: $0, snapshot: .init(configured: true, candidates: danmakuCandidates, selected: 2, query: "Frieren", episode: "2",
                                                               message: FL("找到 \(danmakuCandidates.count) 个剧集")))
        },
        panelState("panel-dandanplay-error", title: FL("弹弹play 弹幕"), size: FlayerMetrics.utilityDandanplaySize, note: "Credentials not saved yet; a failed request in the status line.") {
            FlayerDandanplayPanel(session: $0, snapshot: .init(configured: false, query: "Frieren", message: FlayerRenderFixture.dandanplayKeychainFailure))
        },
    ]
}
