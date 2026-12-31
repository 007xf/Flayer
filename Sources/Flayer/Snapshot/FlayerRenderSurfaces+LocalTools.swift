import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let onlineSize = FlayerMetrics.utilityOnlineSubtitlesSize
    private static let onlineNarrow = CGSize(width: FlayerMetrics.utilityOnlineSubtitlesMinimum.width, height: 660)
    private static let patternsSize = FlayerMetrics.utilityEpisodePatternsSize
    private static let syncSize = FlayerMetrics.utilitySubtitleSyncSize
    private static let editorSize = FlayerMetrics.smartPlaylistEditorSize
    private static let settingsFormSize = CGSize(width: 640, height: 560)

    /// A utility window's content from injected state, drawn at the size the window opens at (taller when this language needs it).
    private static func localToolPanel<Content: View>(_ name: String, group: String = "panel", title: String, size: CGSize, note: String,
                                                      scrollFormToBottom: Bool = false, fixedSize: Bool = false,
                                                      @ViewBuilder _ content: @escaping @MainActor (FlayerSession) -> Content) -> FlayerRenderSurface {
        .init(name: name, group: group, size: size) { env in
            let opening = fixedSize ? size : FlayerUtilityWindows.openingSize(
                designed: size, contentHeight: FlayerUtilityWindows.fittingHeight(of: RoomToolWindow(stage: nil) { content(env.session) }, width: size.width),
                screenHeight: 920)
            var built = toolWindow(env, title: title, size: opening) { content(env.session) }
            built.notes.append("State injected through the panel's fixture; no key, network, keychain, file or analysis was used, and no utility window was opened.")
            if opening.height > size.height {
                built.notes.append("Drawn at the height the window opens at when this state is its first content.")
            }
            built.notes.append(note)
            if scrollFormToBottom {
                built.prepareCapture = { window in
                    guard let scroll = Self.localToolFormScrollView(in: window.contentView), let document = scroll.documentView else { return }
                    let y = document.isFlipped ? max(document.frame.height - scroll.contentView.bounds.height, 0) : 0
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            return built
        }
    }

    private static func localToolFormScrollView(in root: NSView?) -> NSScrollView? {
        guard let root else { return nil }
        if let scroll = root as? NSScrollView, let document = scroll.documentView,
           document.frame.height > scroll.contentView.bounds.height { return scroll }
        return root.subviews.lazy.compactMap { localToolFormScrollView(in: $0) }.first
    }

    // MARK: Online subtitles

    private static let onlineFile = "星环战记 第 12 集.mkv"  // l10n-ignore

    private static let onlineHits = [
        OnlineSubtitleHit(id: "1", language: "zh-cn", fileName: "星环战记.S01E12.1080p.zh-cn.srt", release: "星环战记.S01E12.1080p.WEB-DL", rating: 8.6,  // l10n-ignore
                          downloads: 12480, format: "srt", downloadID: "d1"),
        OnlineSubtitleHit(id: "2", language: "zh-tw", fileName: "星环战记.S01E12.zh-tw.ass", release: "星环战记.S01E12.BluRay", rating: 8.1,  // l10n-ignore
                          downloads: 3302, format: "ass", downloadID: "d2"),
        OnlineSubtitleHit(id: "3", language: "zh-cn", fileName: "星环战记.S01E12.zh-cn.srt", release: "星环战记.S01E12.WEB", rating: 7.4,  // l10n-ignore
                          downloads: 980, format: "srt", downloadID: "d3"),
    ]

    private static func online(_ name: String, size sizeOrNil: CGSize? = nil, atMinimum: Bool = false, note: String, snapshot: FlayerOnlineSubtitleSnapshot) -> FlayerRenderSurface {
        let size = atMinimum ? FlayerMetrics.utilityOnlineSubtitlesMinimum : (sizeOrNil ?? onlineSize)
        return localToolPanel(name, title: FL("在线字幕"), size: size, note: note, scrollFormToBottom: atMinimum, fixedSize: atMinimum) { FlayerOnlineSubtitlePanel(session: $0, snapshot: snapshot) }
    }

    /// The actual inline picker, with a valid selection and with a selection that no longer belongs to the results.
    private static func danmakuSelection(_ name: String, selected: Int64, note: String) -> FlayerRenderSurface {
        let title = "晴空物语"  // l10n-ignore: synthetic title
        let candidates = [DandanplayMatchCandidate(episodeID: 1, animeID: nil, animeTitle: title, episodeTitle: "01", type: nil, shift: 0)]
        return localToolPanel(name, title: FL("弹弹play 弹幕"), size: CGSize(width: FlayerMetrics.utilityDandanplaySize.width, height: 710), note: note) {
            FlayerDandanplayPanel(session: $0, snapshot: .init(configured: true, candidates: candidates, selected: selected, query: title))
        }
    }

    // MARK: Settings account rows

    private static func accountRows(_ name: String, note: String, snapshot: OnlineSubtitleLoginSnapshot) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: settingsFormSize) { env in
            env.fixture.apply(.playing)
            var built = settingsForm(env, size: settingsFormSize) { OnlineSubtitleSettingsSection(snapshot: snapshot) }
            built.notes.append("The real 在线字幕搜索 section on a form of the settings page's width: the whole page would show the section only after a scroll. No keychain was read and no client was built.")  // l10n-ignore: the note is an English caption of the render index
            built.notes.append(note)
            return built
        }
    }

    // MARK: Speech-aligned subtitles

    private static func sync(_ name: String, size sizeOrNil: CGSize? = nil, note: String, _ data: LocalSubtitleSyncData) -> FlayerRenderSurface {
        let size = sizeOrNil ?? syncSize
        return localToolPanel(name, title: FL("语音对齐字幕"), size: size, note: note) { _ in LocalSubtitleSyncView(data: data) }
    }

    // MARK: Smart playlist window

    private static let smartSize = FlayerMetrics.utilitySmartPlaylistsSize

    /// The window's own content at the size it opens at (it fills its window, so no fitting height is measured).
    private static func smartWindow(_ name: String, size sizeOrNil: CGSize? = nil, note: String, _ data: SmartPlaylistWindowData) -> FlayerRenderSurface {
        let size = sizeOrNil ?? smartSize
        return .init(name: name, group: "window", size: size) { env in
            var built = toolWindow(env, title: FL("智能列表"), size: size) { SmartPlaylistWindowView(data: data) }
            built.notes.append("State injected through the window's fixture; no library, service, account or window was used.")
            built.notes.append(note)
            return built
        }
    }

    // MARK: Smart playlist rule editor

    private static func editor(_ name: String, size sizeOrNil: CGSize? = nil, note: String, scrollFormToBottom: Bool = false,
                               _ data: SmartPlaylistRuleEditorData) -> FlayerRenderSurface {
        let size = sizeOrNil ?? editorSize
        let title = data.isNew ? FL("新建智能列表") : FL("编辑智能列表")
        return .init(name: name, group: "dialog", size: size) { env in
            let observedFocus = FlayerLocal<SmartPlaylistEditorFocus?>(nil)
            var built = try localToolPanel(name, group: "dialog", title: title, size: size, note: note,
                                           scrollFormToBottom: scrollFormToBottom) { _ in
                SmartPlaylistRuleEditor(data: data, observeFieldFocus: { observedFocus.value = $0 })
            }.build(env)
            built.collectNotes = { window in
                let isTextResponder = window.firstResponder is NSTextView
                let desired = SmartPlaylistEditorFocus.initial(for: data.draft, isNew: data.isNew)
                if desired == .name {
                    return ["Initial editor focus: name requested; AppKit text responder = \(isTextResponder)."]
                }
                let hit = observedFocus.value == desired
                let observed = observedFocus.value == nil ? "none" : (hit ? "first condition field" : "different field")
                return ["Initial editor focus: first condition field requested; SwiftUI observed = \(observed); AppKit text responder = \(isTextResponder)."]
            }
            return built
        }
    }

    // MARK: Episode patterns

    private static func patterns(_ name: String, size sizeOrNil: CGSize? = nil, note: String, _ data: EpisodePatternsData) -> FlayerRenderSurface {
        let size = sizeOrNil ?? patternsSize
        return localToolPanel(name, title: FL("检测片头片尾"), size: size, note: note) { _ in EpisodePatternsView(data: data) }
    }

    static let localTools: [FlayerRenderSurface] = [
        online("panel-online-subtitles-bundled-signed-out", note: "Release key, optional account signed out; no key editor and no search in progress.",
               snapshot: .init(currentFile: onlineFile, keySource: .builtIn)),
        online("panel-online-subtitles-bundled-signed-in", note: "Release key and a signed-in account; settings offers account management.",
               snapshot: .init(hasToken: true, currentFile: onlineFile, keySource: .builtIn)),
        online("panel-online-subtitles-source-no-key", note: "Source build with no saved key: the key field, disabled search and explicit instructions.",
               snapshot: .init(currentFile: onlineFile)),
        online("panel-online-subtitles-bundled-results", size: CGSize(width: onlineSize.width, height: 700),
               note: "Three manually requested results. Attribution belongs to search, not to each result.",
               snapshot: .init(hits: onlineHits, currentFile: onlineFile, keySource: .builtIn)),
        online("panel-online-subtitles-finished", note: "A completed download on a release build; a synthetic remaining count is not the service limit.",
               snapshot: .init(message: FL("已加载 \(onlineHits[0].fileName)，剩余下载次数：\(2)"), currentFile: onlineFile, keySource: .builtIn)),
        online("panel-online-subtitles-quota", note: "Documented download quota response with a reset time; offline fixture, not a measured service response.",
               snapshot: .init(message: FL("下载失败：\(OpenSubtitlesRESTError.quotaExceeded(Date(timeIntervalSince1970: 1_893_456_000)).localizedDescription)"),
                               currentFile: onlineFile, keySource: .builtIn)),
        online("panel-online-subtitles-expired", note: "Documented sign-in expiry; offline fixture with the real display text, not a measured service response.",
               snapshot: .init(message: OpenSubtitlesRESTError.signInExpired.localizedDescription, currentFile: onlineFile, keySource: .builtIn)),
        online("panel-online-subtitles-narrow-finished", atMinimum: true, note: "Minimum window width and height, scrolled to the status. A long filename and remaining count use the real caption.",
               snapshot: .init(message: FL("已加载 \(onlineHits[0].fileName)，剩余下载次数：\(2)"), currentFile: onlineFile, keySource: .builtIn)),

        danmakuSelection("panel-danmaku-g11-selected", selected: 1, note: "One candidate is selected: the placeholder is absent."),
        danmakuSelection("panel-danmaku-g11-stale", selected: 2, note: "The old selection is absent from the replacement results: the nil row is now valid."),

        accountRows("settings-subtitles-online-bundled", note: "Built-in application key, no user key. No key row or input.",
                    snapshot: .init(hasKey: true, keySource: .builtIn, hasSavedKey: false)),
        accountRows("settings-subtitles-online-bundled-old-key", note: "A previous user key survives but is not used. Only its removal is offered.",
                    snapshot: .init(hasKey: true, keySource: .builtIn, hasSavedKey: true)),
        accountRows("settings-subtitles-online-source", note: "Source build without keys or sign-in; key input and optional account are visible.",
                    snapshot: .init(hasKey: false)),

        online("panel-online-subtitles-script", note: "A key is saved, no login token, script 简繁, nothing searched yet.",  // l10n-ignore: the note is an English caption of the render index
               snapshot: .init(hasKey: true, currentFile: onlineFile)),
        online("panel-online-subtitles-searching", note: "A search is running: spinner, 正在搜索… and 取消搜索; the script row is disabled.",  // l10n-ignore: the note is an English caption of the render index
               snapshot: .init(hasKey: true, searching: true, currentFile: onlineFile)),
        online("panel-online-subtitles-downloading", size: CGSize(width: onlineSize.width, height: 660),
               note: "Three results; the first is downloading (spinner and 取消下载), the other rows cannot be started; the token is saved.",  // l10n-ignore: the note is an English caption of the render index
               snapshot: .init(hasKey: true, hits: onlineHits, downloading: "1", hasToken: true, currentFile: onlineFile)),
        online("panel-online-subtitles-empty-simplified", note: "Script 简体 and a search without a result: the status names the script and what to try.",  // l10n-ignore: the note is an English caption of the render index
               snapshot: .init(hasKey: true, message: OnlineSubtitleRules.emptyMessage(.simplified), script: .simplified, currentFile: onlineFile)),
        online("panel-online-subtitles-offline", note: "A search that failed for lack of a network.",
               snapshot: .init(hasKey: true, message: FL("搜索失败：\(FL("当前无法连接网络。"))"), currentFile: onlineFile)),
        online("panel-online-subtitles-narrow", size: onlineNarrow,
               note: "The minimum width (496 pt) with the same state as the downloading picture. Each row takes the first form that fits: in the source language the four-segment script control and the row buttons still fit; the pop-up and the buttons under the text show in the longer languages (the --language pictures).",
               snapshot: .init(hasKey: true, hits: onlineHits, downloading: "1", hasToken: true, currentFile: onlineFile)),

        accountRows("settings-subtitles-online-token", note: "Key saved, account not signed in: user name, password, 登录 and the always-shown explanation.",  // l10n-ignore: the note is an English caption of the render index
                    snapshot: .init()),
        accountRows("settings-subtitles-online-token-saved", note: "Token saved: the value, 退出登录 and the note after a sign-in.",  // l10n-ignore: the note is an English caption of the render index
                    snapshot: .init(hasToken: true, status: FL("登录令牌已保存到钥匙串"))),
        accountRows("settings-subtitles-online-token-busy", note: "Signing in: the fields and the button are disabled, 正在登录… shows.",  // l10n-ignore: the note is an English caption of the render index
                    snapshot: .init(username: "demo", progress: .signingIn)),
        accountRows("settings-subtitles-online-token-failed", note: "A failed sign-in: the user name stays, the password field is empty.",
                    snapshot: .init(username: "demo", status: FL("登录失败：\(OpenSubtitlesRESTError.invalidCredentials.localizedDescription)"), statusIsWarning: true)),
        accountRows("settings-subtitles-online-token-cleared", note: "After 退出登录 when the server side did not finish: the local token is gone.",  // l10n-ignore: the note is an English caption of the render index
                    snapshot: .init(status: FL("已清除本机的登录令牌，但 OpenSubtitles 端的退出没有完成。"), statusIsWarning: true)),

        sync("panel-subtitle-sync-no-media", note: "No local video plays: the empty state and no run bar.", LocalSubtitleSyncFixture.noMedia),
        sync("panel-subtitle-sync-ready", note: "A video, the .srt of the same name chosen, two audio tracks.", LocalSubtitleSyncFixture.data()),
        sync("panel-subtitle-sync-no-subtitle", note: "The folder holds no .srt: the menu says 未选择 and 开始分析 is disabled.", LocalSubtitleSyncFixture.noSubtitle),  // l10n-ignore: the note is an English caption of the render index
        sync("panel-subtitle-sync-analyzing", note: "An analysis is running: the controls are disabled and the bar shows only 取消.",  // l10n-ignore: the note is an English caption of the render index
             LocalSubtitleSyncFixture.data(phase: .analyzing(long: false))),
        sync("panel-subtitle-sync-result", size: CGSize(width: syncSize.width, height: 760),
             note: "The result: 推后 1.4 秒, the correlation, three supporting regions and three lines to listen to.",  // l10n-ignore: the note is an English caption of the render index
             LocalSubtitleSyncFixture.data(phase: .result(LocalSubtitleSyncFixture.summary))),
        sync("panel-subtitle-sync-result-zero", size: CGSize(width: syncSize.width, height: 760),
             note: "An offset under 0.05 seconds: 不需要调整, both save buttons disabled.",  // l10n-ignore: the note is an English caption of the render index
             LocalSubtitleSyncFixture.data(phase: .result(LocalSubtitleSyncFixture.alignedSummary))),
        sync("panel-subtitle-sync-saved", size: CGSize(width: syncSize.width, height: 760),
             note: "Saved and loaded: the file's name, 在访达中显示 and 重新分析.",  // l10n-ignore: the note is an English caption of the render index
             LocalSubtitleSyncFixture.data(phase: .saved(.init(fileName: "雾港的回声 第 3 集（已对齐）.srt", outcome: .loaded)),  // l10n-ignore
                                           savedFrom: LocalSubtitleSyncFixture.summary)),
        sync("panel-subtitle-sync-error-ambiguous", note: "The kernel found no single offset.",
             LocalSubtitleSyncFixture.data(phase: .failed(LocalSubtitleSyncRules.errorCopy(LocalSignalError.ambiguousAlignment, stage: .preview)))),
        sync("panel-subtitle-sync-error-ffmpeg", note: "FFmpeg is missing.",
             LocalSubtitleSyncFixture.data(phase: .failed(LocalSubtitleSyncRules.errorCopy(LocalSignalError.decoderUnavailable, stage: .preview)))),
        sync("panel-subtitle-sync-media-changed", note: "The video changed while a result was shown: the first screen again with a notice.",
             LocalSubtitleSyncFixture.data(notice: FL("正在播放的视频已更换，上次的分析结果已清除。"))),
        sync("panel-subtitle-sync-narrow", size: CGSize(width: FlayerMetrics.utilitySubtitleSyncMinimum.width, height: 760),
             note: "The minimum width (480 pt) with a result. The bar puts the status and the two buttons on one line when they fit and the status above the buttons when they do not; the --language pictures show the second form.",
             LocalSubtitleSyncFixture.data(phase: .result(LocalSubtitleSyncFixture.summary))),

        smartWindow("window-smart-playlists-empty", note: "No list yet: the empty state with 新建智能列表….", SmartPlaylistWindowFixture.empty),  // l10n-ignore: the note is an English caption of the render index
        smartWindow("window-smart-playlists-results", note: "Three lists, the first selected; eight matches, one row hovered, more to load, a status line.",
                    SmartPlaylistWindowFixture.results),
        smartWindow("window-smart-playlists-loading", note: "The first page took longer than 0.6 s: eight quiet bars.", SmartPlaylistWindowFixture.loading),
        smartWindow("window-smart-playlists-no-matches", note: "The list matches nothing.", SmartPlaylistWindowFixture.noMatches),
        smartWindow("window-smart-playlists-history-off", note: "Play history is off: the notice, 新建 and 编辑 disabled, the list cannot be shown.",  // l10n-ignore: the note is an English caption of the render index
                    SmartPlaylistWindowFixture.historyOff),
        smartWindow("window-smart-playlists-error", note: "The library cannot be read: the error with 重试.", SmartPlaylistWindowFixture.failed),  // l10n-ignore: the note is an English caption of the render index
        smartWindow("window-smart-playlists-cloud-scope", note: "A cloud account as the scope, two matches.", SmartPlaylistWindowFixture.cloud),
        smartWindow("window-smart-playlists-narrow", size: CGSize(width: 520, height: smartSize.height + 80),
                    note: "Under 640 pt wide: the scope and the list as pop-ups and the actions menu. Drawn 80 pt taller than the window opens so that the last row, 加载更多 and the status line show without a scroll.",  // l10n-ignore: the note is an English caption of the render index
                    SmartPlaylistWindowFixture.results),

        editor("sheet-smart-playlist-new", note: "A new list: the empty name and the one starting condition.", SmartPlaylistRuleEditorFixture.new),
        editor("sheet-smart-playlist-edit-group", note: "Four conditions and a group of two: eight nodes.", SmartPlaylistRuleEditorFixture.editGroup),
        editor("sheet-smart-playlist-invalid", note: "A name that is taken and a duration of 0: warning rings, 保存 disabled.", SmartPlaylistRuleEditorFixture.invalid),  // l10n-ignore: the note is an English caption of the render index
        editor("sheet-smart-playlist-conflict", note: "The list was changed meanwhile: the notice with 重新载入.", SmartPlaylistRuleEditorFixture.conflict),  // l10n-ignore: the note is an English caption of the render index
        editor("sheet-smart-playlist-narrow", size: CGSize(width: 480, height: editorSize.height),
               note: "The narrowest form: condition rows wrap when their controls no longer fit together.", SmartPlaylistRuleEditorFixture.editGroup),

        editor("sheet-smart-playlist-condition-limit", note: "A saved list at the 32-node limit: the form is scrolled to the disabled add buttons and the warning.",
               scrollFormToBottom: true, SmartPlaylistRuleEditorFixture.atLimit),

        patterns("panel-episode-patterns-no-eligible-group", note: "No group has three eligible episodes: the whole-window empty state and no run bar.",
                 EpisodePatternsFixture.noEligibleGroup),
        patterns("panel-episode-patterns-select", note: "Six episodes of one season, the first four chosen; episode 5 is another edition and cannot be chosen.",
                 EpisodePatternsFixture.data()),
        patterns("panel-episode-patterns-too-few", note: "Two episodes chosen: the status is a warning and 开始分析 is disabled.",  // l10n-ignore: the note is an English caption of the render index
                 EpisodePatternsFixture.data(selected: [1, 2])),
        patterns("panel-episode-patterns-analyzing", note: "An analysis is running: the controls are disabled and the bar shows only 取消.",  // l10n-ignore: the note is an English caption of the render index
                 EpisodePatternsFixture.data(phase: .analyzing(count: 4, long: false))),
        patterns("panel-episode-patterns-results", size: CGSize(width: patternsSize.width, height: 820),
                 note: "Opening and ending candidates of four episodes; the agreement stands in each section's title.",
                 EpisodePatternsFixture.data(phase: .result(EpisodePatternsFixture.openingEnding))),
        patterns("panel-episode-patterns-one-region", size: CGSize(width: patternsSize.width, height: 820),
                 note: "Only an opening was found: the ending section is one line.",
                 EpisodePatternsFixture.data(phase: .result(EpisodePatternsFixture.openingOnly))),
        patterns("panel-episode-patterns-no-evidence", note: "Nothing repeated enough was found.",
                 EpisodePatternsFixture.data(phase: .noEvidence(tooShort: false))),
        patterns("panel-episode-patterns-error", note: "The kernel found chapters in a file whose chapter count was unknown.",
                 EpisodePatternsFixture.data(phase: .failed(EpisodePatternsRules.errorCopy(LocalSignalError.invalidEpisodeGroup)))),
        patterns("panel-episode-patterns-narrow", size: CGSize(width: FlayerMetrics.utilityEpisodePatternsMinimum.width, height: 820),
                 note: "The minimum width (500 pt) with results; the rows take the narrow form only when the text does not fit.",
                 EpisodePatternsFixture.data(phase: .result(EpisodePatternsFixture.openingEnding))),
    ]

    static func resetLocalTools(_ session: FlayerSession) {}
}
