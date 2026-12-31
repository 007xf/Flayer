import AppKit
import SwiftUI

/// Builds native menus from the backend command catalog so the right-click menu,
/// the menu bar and the command palette expose the same classic command set.
@MainActor
final class FlayerMenuBuilder: NSObject, NSMenuItemValidation {
    private weak var session: FlayerSession?
    private lazy var catalogTree: [CommandMenuNode] =
        session?.controller.commandRuntime?.catalog.menuTree(resource: 101, interface: FlayerL10n.current, listedOnly: true) ?? []

    /// Without a session the menus can be built and read (the shortcut document does), but their items do nothing.
    init(session: FlayerSession?) {
        self.session = session
    }

    /// Full classic popup menu (resource 101).
    func contextMenu() -> NSMenu {
        let menu = NSMenu(title: "Flayer")
        menu.autoenablesItems = true
        guard let session else { return menu }
        if session.model.media != nil {
            menu.addItem(item(FL("播放/暂停"), key: " ", modifiers: [], forFilm: true) { $0.togglePlay() })
            menu.addItem(.separator())
        }
        menu.addItem(item(FL("命令面板…"), key: "k", modifiers: .command) { $0.ui.overlay = .palette })
        menu.addItem(item(FL("打开直播网页…"), key: "l", modifiers: .command) { $0.presentLive() })
        menu.addItem(item(FL("简索…"), key: "f", modifiers: .command) { $0.presentQuickSearch() })
        menu.addItem(item(FL("翻译字幕…"), key: "t", modifiers: .command) { $0.ui.overlay = .translate })
        menu.addItem(item(FL("检查器"), key: "i", modifiers: [.command, .option], needsInspectorStage: true) { $0.ui.toggleInspector() })
        menu.addItem(.separator())
        for node in catalogTree { menu.addItem(menuItem(for: node)) }
        return menu
    }

    /// Menu bar for the Flayer window. Basic macOS menus plus the full catalog tree.
    func mainMenu(registeringIn app: NSApplication? = NSApp) -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu(title: "Flayer")
        let about = NSMenuItem(title: FL("关于 Flayer"), action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        // Standard place: right under 关于. Settings opens on the update row (通用) and the check runs, so the result is seen there.
        appMenu.addItem(item(FL("检查更新…"), key: "", modifiers: []) { session in
            session.onShowSettings?(.general)
            Task { @MainActor in await FlayerUpdateStatusModel.shared.check() }
        })
        appMenu.addItem(.separator())
        appMenu.addItem(item(FL("设置…"), key: ",", modifiers: .command) { $0.onShowSettings?(nil) })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: FL("隐藏 Flayer"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: FL("隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: FL("退出 Flayer"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenuItem(appMenu))

        let file = NSMenu(title: FL("文件"))
        file.addItem(item(FL("打开文件…"), key: "o", modifiers: .command) { $0.presentOpenPanel() })
        file.addItem(item(FL("打开文件夹…"), key: "o", modifiers: [.command, .shift]) { $0.presentOpenPanel(folders: true) })
        file.addItem(item(FL("打开网址…"), key: "u", modifiers: .command) { $0.presentURL() })
        file.addItem(item(FL("打开直播网页…"), key: "l", modifiers: .command) { $0.presentLive() })
        file.addItem(item(FL("直播浏览器…"), key: "l", modifiers: [.command, .shift]) { LiveBrowserWindowController.show(session: $0) })
        file.addItem(item(FL("简索…"), key: "f", modifiers: .command) { $0.presentQuickSearch() })
        file.addItem(item(FL("收藏夹…"), key: "", modifiers: []) { $0.ui.overlay = .favorites })
        file.addItem(item(FL("NAS 与媒体库…"), key: "n", modifiers: [.command, .shift]) { $0.presentDriveBrowser() })
        file.addItem(item(FL("影视"), key: "j", modifiers: [.command, .shift], gate: .vod) { session in
            session.presentVod()
            session.window?.makeKeyAndOrderFront(nil)
        })
        file.addItem(item(FL("影院"), key: "e", modifiers: [.command, .shift], gate: .cinema) { session in
            session.presentCinema()
            session.window?.makeKeyAndOrderFront(nil)
        })
        file.addItem(item(FL("智能列表…"), key: "", modifiers: [], gate: .smartPlaylists) { SmartPlaylistWindow.present(session: $0) })
        file.addItem(.separator())
        file.addItem(item(FL("加载字幕…"), key: "", modifiers: []) { $0.loadExternal(kind: .subtitle) })
        file.addItem(item(FL("加载外部音轨…"), key: "", modifiers: []) { $0.loadExternal(kind: .audio) })
        file.addItem(item(FL("加载弹幕文件…"), key: "", modifiers: []) { $0.presentDanmakuFilePanel() })
        file.addItem(.separator())
        file.addItem(item(FL("截图"), key: "s", modifiers: [.command, .option], forFilm: true) { $0.snapshot() })
        file.addItem(item(FL("关闭", context: "close"), key: "w", modifiers: .command) { session in
            if let keyWindow = NSApp.keyWindow, !(keyWindow.windowController is FlayerWindowController) {
                keyWindow.performClose(nil)
            } else if session.settingsOnScreen {
                // The settings are closed, not the film under them.
                session.leaveSettings()
            } else {
                session.leavePlayback()
            }
        })
        file.delegate = self
        main.addItem(submenuItem(file))

        let edit = NSMenu(title: FL("编辑"))
        // Text fields only get ⌘Z / ⇧⌘Z / ⌘X through these main-menu key equivalents.
        // One item for both: a pending skip (or skip-point removal) the notice offers to undo, else whatever the responder chain can undo.
        let undo = NSMenuItem(title: FL("撤销"), action: #selector(undoOrSkipUndo(_:)), keyEquivalent: "z")
        undo.target = self
        undo.representedObject = Action({ _ in }, gate: .undo)
        edit.addItem(undo)
        let redo = NSMenuItem(title: FL("重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(withTitle: FL("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: FL("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: FL("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: FL("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.delegate = self
        main.addItem(submenuItem(edit))

        let playback = NSMenu(title: FL("播放", context: "playback"))
        playback.addItem(item(FL("播放/暂停"), key: "p", modifiers: [.command, .option], forFilm: true) { $0.togglePlay() })
        playback.addItem(item(FL("停止"), key: ".", modifiers: .command, forFilm: true) { $0.controller.stop() })
        playback.addItem(.separator())
        playback.addItem(item(FL("快进 10 秒"), key: "", modifiers: [], forFilm: true) { $0.seekRelative(10) })
        playback.addItem(item(FL("快退 10 秒"), key: "", modifiers: [], forFilm: true) { $0.seekRelative(-10) })
        playback.addItem(item(FL("回到直播"), key: "l", modifiers: [.command, .option], gate: .returnToLive, forFilm: true) { $0.returnToLive() })
        playback.addItem(item(FL("加速"), key: "]", modifiers: .command, forFilm: true) { $0.stepRate(0.1) })
        playback.addItem(item(FL("减速"), key: "[", modifiers: .command, forFilm: true) { $0.stepRate(-0.1) })
        playback.addItem(item(FL("正常速度"), key: "0", modifiers: [.command, .option], forFilm: true) { $0.setRate(1) })
        playback.addItem(item(FL("A-B 循环"), key: "", modifiers: [], forFilm: true) { $0.toggleABLoop() })
        playback.addItem(item(FL("添加书签"), key: "b", modifiers: .command, forFilm: true) { $0.controller.addBookmark(title: nil) })
        playback.addItem(skipSubmenuItem())
        playback.addItem(.separator())
        playback.addItem(item(FL("翻译字幕…"), key: "t", modifiers: .command) { $0.ui.overlay = .translate })
        playback.delegate = self
        main.addItem(submenuItem(playback))

        let subtitles = NSMenu(title: FL("字幕"))
        subtitles.addItem(item(FL("加载字幕…"), key: "", modifiers: []) { $0.loadExternal(kind: .subtitle) })
        subtitles.addItem(item(FL("在线搜索字幕…"), key: "", modifiers: []) { FlayerOnlineSubtitlePanel.show(session: $0) })
        subtitles.addItem(item(FL("AI 识别字幕…"), key: "", modifiers: []) { FlayerTranscriptionPanel.show(session: $0) })
        subtitles.addItem(item(FL("语音对齐字幕…"), key: "", modifiers: [], gate: .subtitleSync) { LocalSubtitleSyncPanel.present(session: $0) })
        subtitles.addItem(item(FL("翻译字幕…"), key: "", modifiers: []) { $0.ui.overlay = .translate })
        subtitles.addItem(.separator())
        subtitles.addItem(item(FL("字幕浏览器"), key: "", modifiers: []) { $0.ui.overlay = .subtitleBrowser })
        subtitles.addItem(item(FL("弹弹play 弹幕…"), key: "", modifiers: []) { FlayerDandanplayPanel.show(session: $0) })
        subtitles.addItem(.separator())
        subtitles.addItem(item(FL("字幕设置…"), key: "", modifiers: [], needsInspectorStage: true) { $0.ui.toggleInspector(.subtitles) })
        subtitles.addItem(item(FL("字幕样式与翻译偏好…"), key: "", modifiers: []) { $0.onShowSettings?(.subtitles) })
        subtitles.delegate = self
        main.addItem(submenuItem(subtitles))

        let view = NSMenu(title: FL("显示"))
        view.addItem(item(FL("隐藏侧栏"), key: "s", modifiers: [.command, .control], gate: .sidebarToggle) { $0.toggleSidebar() })
        view.addItem(.separator())
        view.addItem(item(FL("命令面板…"), key: "k", modifiers: .command) { $0.ui.overlay = .palette })
        view.addItem(item(FL("检查器"), key: "i", modifiers: [.command, .option], needsInspectorStage: true) { $0.ui.toggleInspector() })
        view.addItem(item(FL("播放列表"), key: "p", modifiers: [.command, .shift], needsInspectorStage: true) { $0.ui.toggleInspector(.playlist) })
        view.addItem(item(FL("媒体信息"), key: "i", modifiers: .command, needsInspectorStage: true) { $0.ui.toggleInspector(.info) })
        view.addItem(item(FL("字幕浏览器"), key: "d", modifiers: [.command, .option]) { $0.ui.overlay = .subtitleBrowser })
        view.addItem(item(FL("场景浏览"), key: "", modifiers: []) { $0.ui.overlay = .sceneBrowser(.time) })
        view.addItem(item(FL("章节与书签浏览"), key: "", modifiers: []) { $0.ui.overlay = .sceneBrowser(.chapters) })
        view.addItem(item(FL("画中画"), key: "", modifiers: [], forFilm: true) { $0.togglePictureInPicture() })
        view.addItem(item(FL("迷你模式"), key: "m", modifiers: [.command, .option]) { $0.onWindowCommand?(.toggleMini) })
        view.addItem(.separator())
        // ⌘1 / ⌘2 are Ctrl+1 / Ctrl+2 of the classic layout: the key router lets the drive browser and the cinema page have them first
        // while either is on screen (`FlayerKeyRouting.route`). One item per key: its title and action follow the page on screen.
        view.addItem(item(FL("以网格显示"), key: "1", modifiers: .command, gate: .layoutFirst) { session in
            if session.ui.cinemaOnScreen(hasMedia: session.filmIsHere, cinemaEnabled: Self.preferences(of: session).allowsLocal(.cinema)) {
                session.selectCinemaMode(.shelves)
            } else {
                FlayerPreferencesStore.shared.value.driveBrowserLayout = .grid
            }
        })
        view.addItem(item(FL("以列表显示"), key: "2", modifiers: .command, gate: .layoutSecond) { session in
            if session.ui.cinemaOnScreen(hasMedia: session.filmIsHere, cinemaEnabled: Self.preferences(of: session).allowsLocal(.cinema)) {
                session.setCinemaDisplayMode(.posterWall)
            } else {
                FlayerPreferencesStore.shared.value.driveBrowserLayout = .list
            }
        })
        view.addItem(item(FL("显示字幕文件"), key: "", modifiers: [], needsDriveBrowser: true, checked: { $0.driveBrowserShowsSubtitles }) { _ in
            FlayerPreferencesStore.shared.value.driveBrowserShowsSubtitles.toggle()
        })
        view.addItem(item(FL("标记为已看"), key: "u", modifiers: [.command, .shift], needsDriveBrowser: true, marksDriveItems: true) {
            $0.driveBrowser.markFromMenu(in: $0.driveBrowser.preferredVisibleEntries())
        })
        view.addItem(item(FL("刷新"), key: "r", modifiers: .command, needsDriveBrowser: true) { $0.driveBrowser.reload() })
        view.addItem(item(FL("全屏浏览影院"), key: "", modifiers: [], gate: .cinemaFullBrowse) { $0.toggleCinemaFullBrowse() })
        view.addItem(.separator())
        // ⌘0 stays free for the classic layout (Ctrl+0 按文件夹), so 标准 has no key.
        view.addItem(item(FL("放大界面文字"), key: "=", modifiers: .command) { [weak self] in self?.stepTextSize($0, by: 1) })
        view.addItem(item(FL("缩小界面文字"), key: "-", modifiers: .command) { [weak self] in self?.stepTextSize($0, by: -1) })
        view.addItem(item(FL("标准界面文字"), key: "", modifiers: []) { [weak self] in self?.stepTextSize($0, by: 0) })
        view.addItem(.separator())
        let fullscreen = NSMenuItem(title: FL("全屏"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullscreen.keyEquivalentModifierMask = [.command, .control]
        view.addItem(fullscreen)
        view.delegate = self
        main.addItem(submenuItem(view))

        let all = NSMenu(title: FL("全部功能"))
        for node in catalogTree { all.addItem(menuItem(for: node)) }
        main.addItem(submenuItem(all))

        let window = NSMenu(title: FL("窗口"))
        // Brings the player back after its window was closed.
        window.addItem(item(FL("播放器窗口"), key: "", modifiers: []) { session in
            session.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        })
        window.addItem(.separator())
        window.addItem(withTitle: FL("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: FL("缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        main.addItem(submenuItem(window))
        app?.windowsMenu = window

        let help = NSMenu(title: FL("帮助"))
        help.addItem(item(FL("命令面板"), key: "k", modifiers: .command) { $0.ui.overlay = .palette })
        help.addItem(item(FL("键盘快捷键"), key: "", modifiers: []) { _ in NSWorkspace.shared.open(FlayerShortcutsDocument.url) })
        help.addItem(.separator())
        for (title, kind) in [(FL("致谢"), FlayerLegalDocuments.Kind.acknowledgements), (FL("开源许可"), .thirdPartyNotices)] {
            let entry = NSMenuItem(title: title, action: #selector(openLegalDocument(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = kind.fileName
            help.addItem(entry)
        }
        main.addItem(submenuItem(help))
        app?.helpMenu = help
        if let session { apply(gateInput(for: session), to: main) }
        return main
    }

    /// Refreshes every submenu delegate so `isHidden` reflects current feature switches before reading menu shortcuts.
    static func refreshSubmenus(in menu: NSMenu?) {
        guard let menu else { return }
        menu.delegate?.menuNeedsUpdate?(menu)
        for item in menu.items {
            if let submenu = item.submenu { refreshSubmenus(in: submenu) }
        }
    }

    // MARK: - Items

    private final class Action: NSObject {
        let run: (FlayerSession) -> Void
        /// True for the items that open the inspector (检查器, 播放列表, 媒体信息, 字幕设置…): the inspector is drawn only while a video is shown outside mini mode.
        let needsInspectorStage: Bool
        /// True for the items that act on the drive browser (以网格显示, 以列表显示, 显示字幕文件): enabled only while it is on screen.
        let needsDriveBrowser: Bool
        /// True for 标记为已看 / 标记为未看 (⌘⇧U): its title and whether it is enabled follow the browser's selection or focused video.
        let marksDriveItems: Bool
        /// The preference a checkmark item mirrors.
        let checked: ((FlayerPreferences) -> Bool)?
        /// The item's presence, enablement, title, checkmark and tooltip come from `FlayerMenuGate` (the new items of 0.7.0).
        let gate: FlayerMenuItemID?
        /// True for the items that do something to the film itself: nothing on the way back from it.
        let forFilm: Bool
        init(_ run: @escaping (FlayerSession) -> Void, needsInspectorStage: Bool = false, needsDriveBrowser: Bool = false,
             marksDriveItems: Bool = false, checked: ((FlayerPreferences) -> Bool)? = nil, gate: FlayerMenuItemID? = nil,
             forFilm: Bool = false) {
            self.run = run; self.needsInspectorStage = needsInspectorStage; self.needsDriveBrowser = needsDriveBrowser
            self.marksDriveItems = marksDriveItems; self.checked = checked; self.gate = gate; self.forFilm = forFilm
        }
    }

    /// Whether 显示 › 检查器 can do anything: the inspector is drawn only while media is shown and not in mini mode, so on the
    /// home screen the item would flip a hidden state without any visible effect.
    static func inspectorItemEnabled(hasMedia: Bool, isMiniMode: Bool) -> Bool { hasMedia && !isMiniMode }

    /// 界面文字大小 one step up or down; 0 returns to 标准.
    private func stepTextSize(_ session: FlayerSession, by delta: Int) {
        let store = FlayerPreferencesStore.shared
        let size = delta == 0 ? FlayerTextSize.standard : store.value.interfaceTextSize.stepped(delta)
        store.value.interfaceTextSize = size
        session.ui.showOSD(FL("界面文字大小：\(size.title)"), symbol: "textformat.size")
    }

    private func item(_ title: String, key: String, modifiers: NSEvent.ModifierFlags, needsInspectorStage: Bool = false,
                      needsDriveBrowser: Bool = false, marksDriveItems: Bool = false, checked: ((FlayerPreferences) -> Bool)? = nil,
                      gate: FlayerMenuItemID? = nil, forFilm: Bool = false, run: @escaping (FlayerSession) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.representedObject = Action(run, needsInspectorStage: needsInspectorStage, needsDriveBrowser: needsDriveBrowser,
                                        marksDriveItems: marksDriveItems, checked: checked, gate: gate, forFilm: forFilm)
        return item
    }

    /// 播放 › 跳过 ▸: the parent stays enabled (it shows that the feature exists); its items follow `FlayerMenuGate`.
    private func skipSubmenuItem() -> NSMenuItem {
        let menu = NSMenu(title: FL("跳过"))
        menu.addItem(item(FL("片头到这里"), key: "", modifiers: [], gate: .skipIntroEnd, forFilm: true) { $0.markVodSkip(.introEnd) })
        menu.addItem(item(FL("片尾从这里"), key: "", modifiers: [], gate: .skipOutroStart, forFilm: true) { $0.markVodSkip(.outroStart) })
        menu.addItem(.separator())
        menu.addItem(item(FL("片中段从这里开始"), key: "", modifiers: [], gate: .skipMidrollStart, forFilm: true) { $0.markVodSkip(.midrollStart) })
        menu.addItem(item(FL("片中段到这里结束"), key: "", modifiers: [], gate: .skipMidrollEnd, forFilm: true) { $0.markVodSkip(.midrollEnd) })
        menu.addItem(.separator())
        menu.addItem(item(FL("清除本剧跳过点"), key: "", modifiers: [], gate: .skipClear, forFilm: true) { $0.clearVodSkipPoints() })
        let parent = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        parent.submenu = menu
        parent.representedObject = Action({ _ in }, gate: .skip)
        return parent
    }

    /// The gate of a menu item built by this builder; nil for the items that are always there.
    func gate(of item: NSMenuItem) -> FlayerMenuItemID? { (item.representedObject as? Action)?.gate }

    static func preferences(of session: FlayerSession) -> FlayerPreferences { (session.attachedPreferences ?? FlayerPreferencesStore.shared).value }

    /// What the gate needs to know, read from the session and the key window.
    func gateInput(for session: FlayerSession) -> FlayerMenuGateInput {
        let preferences = Self.preferences(of: session)
        let hasMedia = session.filmIsHere
        let keyWindow = NSApp?.keyWindow
        var input = FlayerMenuGateInput(preferences: preferences)
        // The player says something of the film that is being left until it is closed.
        let isLeft = session.ui.roomMove == .leaving
        input.skipMenu = isLeft ? VodSkipRules.menuStateWithoutFilm : session.vodSkipMenuState()
        input.canReturnToLive = !isLeft && session.canReturnToLive
        input.pendingUndoTitle = isLeft ? nil : session.pendingPlayerUndoTitle
        input.isLocalFilePlayback = !isLeft && session.model.media?.sourceURL?.isFileURL == true
        input.hasMedia = hasMedia
        input.driveBrowserOnScreen = session.ui.driveBrowserOnScreen(hasMedia: hasMedia)
        input.cinemaOnScreen = session.ui.cinemaOnScreen(hasMedia: hasMedia, cinemaEnabled: preferences.allowsLocal(.cinema))
        input.isCinemaFullBrowse = session.isCinemaFullBrowse
        input.cinemaDisplayMode = session.cinemaSelectedMode
        input.sidebarHidden = session.ui.navigation.sidebarHidden
        input.windowFitsSidebar = session.window.map { HomeLayout.frame(windowWidth: $0.frame.width).sidebarVisible } ?? true
        input.keyWindowIsPlayer = Self.mainWindowAcceptsDriveMenu(keyWindow: keyWindow)
        input.isEditingText = keyWindow.map { FlayerInputOwnership.isEditing(in: $0) } ?? false
        input.responderCanUndo = NSApp?.target(forAction: Selector(("undo:")), to: nil, from: nil) != nil
        return input
    }

    /// Sets presence, title, checkmark and tooltip of every gated item below `menu` (submenus included) from `input`, and hides the
    /// separators that would stand first, last or next to another separator. Items without a gate are left alone.
    func apply(_ input: FlayerMenuGateInput, to menu: NSMenu) {
        let state = FlayerMenuGate.state(input)
        func update(_ menu: NSMenu) {
            for item in menu.items {
                if let gate = (item.representedObject as? Action)?.gate {
                    let entry = state[gate]
                    item.isHidden = !entry.isVisible
                    if let title = entry.title { item.title = title }
                    if let checked = entry.isChecked { item.state = checked ? .on : .off }
                    item.toolTip = entry.isEnabled ? nil : entry.toolTip
                }
                if let submenu = item.submenu { update(submenu) }
            }
            var previousVisibleIsItem = false
            for item in menu.items where item.isSeparatorItem {
                item.isHidden = false
            }
            for item in menu.items {
                if item.isSeparatorItem {
                    if !previousVisibleIsItem { item.isHidden = true } else { previousVisibleIsItem = false }
                } else if !item.isHidden {
                    previousVisibleIsItem = true
                }
            }
            if let last = menu.items.last(where: { !$0.isHidden }), last.isSeparatorItem { last.isHidden = true }
        }
        update(menu)
    }

    /// Whether a gated item can be chosen now: visible and enabled. Also applies its title, checkmark and tooltip.
    func validate(_ menuItem: NSMenuItem, gate: FlayerMenuItemID, input: FlayerMenuGateInput) -> Bool {
        let entry = FlayerMenuGate.state(input)[gate]
        if let title = entry.title { menuItem.title = title }
        if let checked = entry.isChecked { menuItem.state = checked ? .on : .off }
        menuItem.toolTip = entry.isEnabled ? nil : entry.toolTip
        return entry.isVisible && entry.isEnabled
    }

    /// 编辑 › 撤销…: the skip (or removal of a skip point) the notice offers to undo while that applies, else the responder chain's undo.
    /// The selector stays `undo:` (what the item has always had), so the menu keeps answering to the standard action name.
    @objc(undo:) private func undoOrSkipUndo(_ sender: NSMenuItem) {
        guard let session else { return }
        if FlayerMenuGate.playerUndoApplies(gateInput(for: session)) {
            session.undoPendingPlayerAction()
        } else {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: sender)
        }
    }

    private func submenuItem(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private func menuItem(for node: CommandMenuNode) -> NSMenuItem {
        if node.children.isEmpty, let id = node.commandID {
            let item = NSMenuItem(title: FlayerCommandText.title(node.title), action: #selector(runCommand(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id.rawValue
            return item
        }
        let submenu = NSMenu(title: node.title)
        for child in node.children { submenu.addItem(menuItem(for: child)) }
        let item = NSMenuItem(title: node.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func showAbout() { FlayerAboutPanel.show() }

    @objc private func openLegalDocument(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let kind = FlayerLegalDocuments.Kind.allCases.first(where: { $0.fileName == name }) else { return }
        FlayerLegalDocuments.open(kind)
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        guard let session, let action = sender.representedObject as? Action else { return }
        if action.forFilm, session.ui.roomMove == .leaving { return }
        action.run(session)
    }

    @objc private func runCommand(_ sender: NSMenuItem) {
        guard let session, let raw = sender.representedObject as? String else { return }
        session.perform(FlayerCommandID(rawValue: raw))
    }

    /// True when the player window is key (or when no window is key yet, e.g. in headless unit tests).
    static func mainWindowAcceptsDriveMenu(keyWindow: NSWindow? = NSApp.keyWindow) -> Bool {
        guard let keyWindow else { return true }
        return keyWindow.windowController is FlayerWindowController
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let gate = (menuItem.representedObject as? Action)?.gate {
            guard let session else { return false }
            return validate(menuItem, gate: gate, input: gateInput(for: session))
        }
        if menuItem.action == #selector(runAction(_:)), let action = menuItem.representedObject as? Action, action.needsDriveBrowser {
            if let checked = action.checked { menuItem.state = checked(FlayerPreferencesStore.shared.value) ? .on : .off }
            guard let session, Self.mainWindowAcceptsDriveMenu() else { return false }
            guard session.ui.driveBrowserOnScreen(hasMedia: session.filmIsHere) else { return false }
            if action.marksDriveItems {
                let target = session.driveBrowser.markMenu(in: session.driveBrowser.preferredVisibleEntries())
                menuItem.title = target.markWatched ? FL("标记为已看") : FL("标记为未看")
                return target.isEnabled
            }
            return true
        }
        if menuItem.action == #selector(runAction(_:)), let action = menuItem.representedObject as? Action, action.needsInspectorStage {
            guard let session else { return false }
            return Self.inspectorItemEnabled(hasMedia: session.filmIsHere, isMiniMode: session.ui.isMiniMode)
        }
        guard menuItem.action == #selector(runCommand(_:)),
              let session, let raw = menuItem.representedObject as? String else { return true }
        let id = FlayerCommandID(rawValue: raw)
        let state = session.controller.state(of: id)
        menuItem.state = (session.frontendChecked(id) ?? state.isChecked) ? .on : .off
        if let title = state.title { menuItem.title = FlayerCommandText.stateTitle(title) }
        menuItem.toolTip = state.isEnabled ? nil : state.disabledReason.map(FlayerL10n.display)
        return state.isEnabled
    }
}

extension FlayerMenuBuilder: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let session else { return }
        apply(gateInput(for: session), to: menu)
    }
}

// MARK: - Gate

/// The menu items whose presence, enablement, title, checkmark or tooltip depend on the switches or on the situation (task-split 1.2a).
enum FlayerMenuItemID: Hashable, CaseIterable {
    case vod, cinema, smartPlaylists, undo, returnToLive
    case skip, skipIntroEnd, skipOutroStart, skipMidrollStart, skipMidrollEnd, skipClear
    case subtitleSync, sidebarToggle, layoutFirst, layoutSecond, cinemaFullBrowse
}

/// Everything the gate reads. A plain value: tests build it directly; `FlayerMenuBuilder.gateInput(for:)` fills it from the session.
struct FlayerMenuGateInput {
    var preferences = FlayerPreferences()
    var skipMenu = VodSkipMenuState()
    var canReturnToLive = false
    var pendingUndoTitle: String?
    /// The playing item is a local file (its URL is a file URL).
    var isLocalFilePlayback = false
    var hasMedia = false
    /// The drive browser is on screen (its page or its panel).
    var driveBrowserOnScreen = false
    /// The cinema page is on screen (`FlayerUIState.cinemaOnScreen`).
    var cinemaOnScreen = false
    var isCinemaFullBrowse = false
    /// The mode on screen (`FlayerSession.cinemaSelectedMode`), which is not always the preference.
    var cinemaDisplayMode: CinemaDisplayMode = .shelves
    var sidebarHidden = false
    /// The window is wide enough for the sidebar (`HomeLayout.frame(windowWidth:).sidebarVisible`).
    var windowFitsSidebar = true
    /// The key window is the player window (or none is key yet).
    var keyWindowIsPlayer = true
    /// A text field of the key window is being edited.
    var isEditingText = false
    /// Something in the responder chain answers `undo:`.
    var responderCanUndo = false
}

struct FlayerMenuItemState: Equatable {
    var isVisible = true
    var isEnabled = true
    /// Why the item is disabled; nil when it is enabled or no reason is shown.
    var toolTip: String?
    /// The title that replaces the item's own; nil keeps it.
    var title: String?
    /// The checkmark; nil for an item without one.
    var isChecked: Bool?
}

struct FlayerMenuGateState {
    fileprivate var items: [FlayerMenuItemID: FlayerMenuItemState] = [:]
    subscript(id: FlayerMenuItemID) -> FlayerMenuItemState { items[id] ?? FlayerMenuItemState() }
}

/// The rules of the new menu items (spec app-shell 8.3, 8.4). An item whose switch is off is not visible, and a hidden item is also
/// not enabled, so that its shortcut does nothing either.
enum FlayerMenuGate {
    /// 编辑 › 撤销… undoes the player's pending action (the key window is the player, no text is being edited, something is pending).
    static func playerUndoApplies(_ input: FlayerMenuGateInput) -> Bool {
        input.keyWindowIsPlayer && !input.isEditingText && input.pendingUndoTitle != nil
    }

    static func state(_ input: FlayerMenuGateInput) -> FlayerMenuGateState {
        let p = input.preferences
        var out = FlayerMenuGateState()
        func set(_ id: FlayerMenuItemID, visible: Bool = true, enabled: Bool = true, tip: @autoclosure () -> String? = nil,
                 title: String? = nil, checked: Bool? = nil) {
            out.items[id] = FlayerMenuItemState(isVisible: visible, isEnabled: visible && enabled, toolTip: enabled ? nil : tip(),
                                                title: title, isChecked: checked)
        }
        let stopped = !input.hasMedia
        set(.vod, visible: p.vodEnabled, enabled: stopped, tip: FL("停止播放后可用"))
        set(.cinema, visible: p.allowsLocal(.cinema), enabled: stopped, tip: FL("停止播放后可用"))
        set(.smartPlaylists, visible: p.allowsLocal(.smartPlaylists))

        if playerUndoApplies(input), let title = input.pendingUndoTitle {
            set(.undo, title: title)
        } else {
            set(.undo, enabled: input.responderCanUndo, title: FL("撤销"))
        }

        set(.returnToLive, enabled: input.canReturnToLive, tip: FL("只在直播可回看时可用"))

        let skips = p.allowsVod(.skipPoints), midroll = p.allowsVod(.midrollSkips)
        let skip = input.skipMenu
        let canMark = skip.isPresent && skip.canMark
        set(.skip, visible: skips)
        set(.skipIntroEnd, visible: skips, enabled: canMark, tip: FL("只在播放影视时可用"))
        set(.skipOutroStart, visible: skips, enabled: canMark, tip: FL("只在播放影视时可用"))
        set(.skipMidrollStart, visible: midroll, enabled: canMark, tip: FL("只在播放影视时可用"))
        set(.skipMidrollEnd, visible: midroll, enabled: canMark && skip.canEndMidroll, tip: FL("只在播放影视时可用"))
        set(.skipClear, visible: skips, enabled: skip.isPresent && skip.hasPoints, tip: FL("只在播放影视时可用"),
            title: skip.clearTitle.isEmpty ? FL("清除本剧跳过点") : skip.clearTitle)

        set(.subtitleSync, visible: p.allowsLocal(.subtitleSync), enabled: input.isLocalFilePlayback, tip: FL("只在播放本机文件时可用"))

        let sidebarTip: () -> String? = { input.hasMedia ? FL("停止播放后可用") : FL("窗口太窄，放不下侧栏") }
        set(.sidebarToggle, enabled: stopped && input.windowFitsSidebar, tip: sidebarTip(),
            title: (input.sidebarHidden || !input.windowFitsSidebar) ? FL("显示侧栏") : FL("隐藏侧栏"))

        let layoutAvailable = input.keyWindowIsPlayer && (input.driveBrowserOnScreen || input.cinemaOnScreen)
        set(.layoutFirst, enabled: layoutAvailable, title: input.cinemaOnScreen ? FL("以货架显示") : FL("以网格显示"),
            checked: input.cinemaOnScreen ? input.cinemaDisplayMode == .shelves : p.driveBrowserLayout == .grid)
        set(.layoutSecond, enabled: layoutAvailable, title: input.cinemaOnScreen ? FL("以海报墙显示") : FL("以列表显示"),
            checked: input.cinemaOnScreen ? input.cinemaDisplayMode == .posterWall : p.driveBrowserLayout == .list)

        set(.cinemaFullBrowse, visible: p.allowsLocal(.cinema), enabled: input.cinemaOnScreen, tip: FL("只在影院页可用"),
            checked: input.isCinemaFullBrowse)
        return out
    }
}

extension FlayerSession {
    /// 显示 › 隐藏侧栏 / 显示侧栏, and the top row's button that shows a sidebar the user hid: one method, so that both do the same.
    func toggleSidebar() {
        let hidden = ui.navigation.sidebarHidden
        withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: FlayerAccessibility.reduceMotion)) {
            ui.navigation.setSidebarHidden(!hidden)
        }
    }
}
