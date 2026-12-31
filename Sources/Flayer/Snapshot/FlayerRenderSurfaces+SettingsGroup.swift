import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let aboutSize = CGSize(width: FlayerMetrics.aboutWidth, height: 484)

    /// The page with one search typed in: the column lists only the categories that match.
    private static func sidebar(_ name: String, search: String, selection: FlayerSettingsPage, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: settingsWindowSize) { env in
            var built = settingsWindow(env, size: settingsWindowSize) { state in
                state.selection = selection
                state.search = search
            }
            built.notes.append(note)
            return built
        }
    }

    private static func about() -> FlayerRenderSurface {
        .init(name: "about", group: "window", size: aboutSize) { env in
            // The real window takes the content's fitting size (`FlayerAboutWindowController`), so the picture does too (D8): a language
            // whose capsules stand in a column shows the window grown in height.
            let height = FlayerUtilityWindows.fittingHeight(of: RoomToolWindow(stage: nil) { FlayerAboutView() }, width: aboutSize.width) ?? aboutSize.height
            let size = CGSize(width: aboutSize.width, height: height)
            var built = toolWindow(env, title: FL("关于 Flayer"), size: size) { FlayerAboutView() }
            built.notes.append("The About window's content. The real window has no visible title (the title bar is transparent) and is sized to its content; drawn at that fitting size.")
            return built
        }
    }

    private static func panelState<Content: View>(_ name: String, title: String, size: CGSize, note: String,
                                                  @ViewBuilder _ content: @escaping @MainActor (FlayerSession) -> Content) -> FlayerRenderSurface {
        .init(name: name, group: "panel", size: size) { env in
            // The same rule the real window opens by: the designed size, taller when this language's content needs it.
            let opening = FlayerUtilityWindows.openingSize(designed: size,
                                                           contentHeight: FlayerUtilityWindows.fittingHeight(of: RoomToolWindow(stage: nil) { content(env.session) }, width: size.width),
                                                           screenHeight: 920)
            var built = toolWindow(env, title: title, size: opening) { content(env.session) }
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
        sidebar("settings-sidebar", search: "", selection: .pane(.video), note: "All seventeen categories, one chosen (the band of light); the search field is empty."),
        sidebar("settings-sidebar-search", search: "opensubtitles", selection: .pane(.subtitles), note: "The search \"opensubtitles\": only the matching pages are listed."),
        sidebar("settings-sidebar-empty", search: "zzzz", selection: .pane(.general), note: "A search without a match: one sentence in place of the categories; the page stays."),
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
