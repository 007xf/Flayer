import AppKit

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
            menu.addItem(item(FL("播放/暂停"), key: " ", modifiers: []) { $0.togglePlay() })
            menu.addItem(.separator())
        }
        menu.addItem(item(FL("命令面板…"), key: "k", modifiers: .command) { $0.ui.overlay = .palette })
        menu.addItem(item(FL("打开直播网页…"), key: "l", modifiers: .command) { $0.presentLive() })
        menu.addItem(item(FL("简索…"), key: "f", modifiers: .command) { $0.ui.overlay = .quickSearch(.files) })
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
        file.addItem(item(FL("简索…"), key: "f", modifiers: .command) { $0.ui.overlay = .quickSearch(.files) })
        file.addItem(item(FL("收藏夹…"), key: "", modifiers: []) { $0.ui.overlay = .favorites })
        file.addItem(item(FL("NAS 与媒体库…"), key: "n", modifiers: [.command, .shift]) { $0.presentDriveBrowser() })
        file.addItem(.separator())
        file.addItem(item(FL("加载字幕…"), key: "", modifiers: []) { $0.loadExternal(kind: .subtitle) })
        file.addItem(item(FL("加载外部音轨…"), key: "", modifiers: []) { $0.loadExternal(kind: .audio) })
        file.addItem(item(FL("加载弹幕文件…"), key: "", modifiers: []) { $0.presentDanmakuFilePanel() })
        file.addItem(.separator())
        file.addItem(item(FL("截图"), key: "s", modifiers: [.command, .option]) { $0.snapshot() })
        file.addItem(item(FL("关闭", context: "close"), key: "w", modifiers: .command) { session in
            if let keyWindow = NSApp.keyWindow, !(keyWindow.windowController is FlayerWindowController) {
                keyWindow.performClose(nil)
            } else {
                session.controller.close()
            }
        })
        main.addItem(submenuItem(file))

        let edit = NSMenu(title: FL("编辑"))
        // Text fields only get ⌘Z / ⇧⌘Z / ⌘X through these main-menu key equivalents.
        edit.addItem(withTitle: FL("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: FL("重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(withTitle: FL("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: FL("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: FL("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: FL("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenuItem(edit))

        let playback = NSMenu(title: FL("播放", context: "playback"))
        playback.addItem(item(FL("播放/暂停"), key: "p", modifiers: [.command, .option]) { $0.togglePlay() })
        playback.addItem(item(FL("停止"), key: ".", modifiers: .command) { $0.controller.stop() })
        playback.addItem(.separator())
        playback.addItem(item(FL("快进 10 秒"), key: "", modifiers: []) { $0.seekRelative(10) })
        playback.addItem(item(FL("快退 10 秒"), key: "", modifiers: []) { $0.seekRelative(-10) })
        playback.addItem(item(FL("加速"), key: "]", modifiers: .command) { $0.stepRate(0.1) })
        playback.addItem(item(FL("减速"), key: "[", modifiers: .command) { $0.stepRate(-0.1) })
        playback.addItem(item(FL("正常速度"), key: "0", modifiers: [.command, .option]) { $0.setRate(1) })
        playback.addItem(item(FL("A-B 循环"), key: "", modifiers: []) { $0.toggleABLoop() })
        playback.addItem(item(FL("添加书签"), key: "b", modifiers: .command) { $0.controller.addBookmark(title: nil) })
        playback.addItem(.separator())
        playback.addItem(item(FL("翻译字幕…"), key: "t", modifiers: .command) { $0.ui.overlay = .translate })
        main.addItem(submenuItem(playback))

        let subtitles = NSMenu(title: FL("字幕"))
        subtitles.addItem(item(FL("加载字幕…"), key: "", modifiers: []) { $0.loadExternal(kind: .subtitle) })
        subtitles.addItem(item(FL("在线搜索字幕…"), key: "", modifiers: []) { FlayerOnlineSubtitlePanel.show(session: $0) })
        subtitles.addItem(item(FL("AI 识别字幕…"), key: "", modifiers: []) { FlayerTranscriptionPanel.show(session: $0) })
        subtitles.addItem(item(FL("翻译字幕…"), key: "", modifiers: []) { $0.ui.overlay = .translate })
        subtitles.addItem(.separator())
        subtitles.addItem(item(FL("字幕浏览器"), key: "", modifiers: []) { $0.ui.overlay = .subtitleBrowser })
        subtitles.addItem(item(FL("弹弹play 弹幕…"), key: "", modifiers: []) { FlayerDandanplayPanel.show(session: $0) })
        subtitles.addItem(.separator())
        subtitles.addItem(item(FL("字幕设置…"), key: "", modifiers: [], needsInspectorStage: true) { $0.ui.toggleInspector(.subtitles) })
        subtitles.addItem(item(FL("字幕样式与翻译偏好…"), key: "", modifiers: []) { $0.onShowSettings?(.subtitles) })
        main.addItem(submenuItem(subtitles))

        let view = NSMenu(title: FL("显示"))
        view.addItem(item(FL("命令面板…"), key: "k", modifiers: .command) { $0.ui.overlay = .palette })
        view.addItem(item(FL("检查器"), key: "i", modifiers: [.command, .option], needsInspectorStage: true) { $0.ui.toggleInspector() })
        view.addItem(item(FL("播放列表"), key: "p", modifiers: [.command, .shift], needsInspectorStage: true) { $0.ui.toggleInspector(.playlist) })
        view.addItem(item(FL("媒体信息"), key: "i", modifiers: .command, needsInspectorStage: true) { $0.ui.toggleInspector(.info) })
        view.addItem(item(FL("字幕浏览器"), key: "d", modifiers: [.command, .option]) { $0.ui.overlay = .subtitleBrowser })
        view.addItem(item(FL("场景浏览"), key: "", modifiers: []) { $0.ui.overlay = .sceneBrowser(.time) })
        view.addItem(item(FL("章节与书签浏览"), key: "", modifiers: []) { $0.ui.overlay = .sceneBrowser(.chapters) })
        view.addItem(item(FL("画中画"), key: "", modifiers: []) { $0.togglePictureInPicture() })
        view.addItem(item(FL("迷你模式"), key: "m", modifiers: [.command, .option]) { $0.onWindowCommand?(.toggleMini) })
        view.addItem(.separator())
        // The drive browser's own items (enabled while it is on screen). ⌘1 / ⌘2 are Ctrl+1 / Ctrl+2 of the classic layout: the key router
        // lets the browser have them first while it has key focus (`FlayerKeyRouting.isDriveBrowserChord`).
        view.addItem(item(FL("以网格显示"), key: "1", modifiers: .command, needsDriveBrowser: true, checked: { $0.driveBrowserLayout == .grid }) { _ in
            FlayerPreferencesStore.shared.value.driveBrowserLayout = .grid
        })
        view.addItem(item(FL("以列表显示"), key: "2", modifiers: .command, needsDriveBrowser: true, checked: { $0.driveBrowserLayout == .list }) { _ in
            FlayerPreferencesStore.shared.value.driveBrowserLayout = .list
        })
        view.addItem(item(FL("显示字幕文件"), key: "", modifiers: [], needsDriveBrowser: true, checked: { $0.driveBrowserShowsSubtitles }) { _ in
            FlayerPreferencesStore.shared.value.driveBrowserShowsSubtitles.toggle()
        })
        view.addItem(item(FL("标记为已看"), key: "u", modifiers: [.command, .shift], needsDriveBrowser: true, marksDriveItems: true) {
            $0.driveBrowser.markFromMenu(in: $0.driveBrowser.preferredVisibleEntries())
        })
        view.addItem(item(FL("刷新"), key: "r", modifiers: .command, needsDriveBrowser: true) { $0.driveBrowser.reload() })
        view.addItem(.separator())
        // ⌘0 stays free for the classic layout (Ctrl+0 按文件夹), so 标准 has no key.
        view.addItem(item(FL("放大界面文字"), key: "=", modifiers: .command) { [weak self] in self?.stepTextSize($0, by: 1) })
        view.addItem(item(FL("缩小界面文字"), key: "-", modifiers: .command) { [weak self] in self?.stepTextSize($0, by: -1) })
        view.addItem(item(FL("标准界面文字"), key: "", modifiers: []) { [weak self] in self?.stepTextSize($0, by: 0) })
        view.addItem(.separator())
        let fullscreen = NSMenuItem(title: FL("全屏"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullscreen.keyEquivalentModifierMask = [.command, .control]
        view.addItem(fullscreen)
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
        return main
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
        init(_ run: @escaping (FlayerSession) -> Void, needsInspectorStage: Bool = false, needsDriveBrowser: Bool = false,
             marksDriveItems: Bool = false, checked: ((FlayerPreferences) -> Bool)? = nil) {
            self.run = run; self.needsInspectorStage = needsInspectorStage; self.needsDriveBrowser = needsDriveBrowser
            self.marksDriveItems = marksDriveItems; self.checked = checked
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
                      run: @escaping (FlayerSession) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.representedObject = Action(run, needsInspectorStage: needsInspectorStage, needsDriveBrowser: needsDriveBrowser,
                                        marksDriveItems: marksDriveItems, checked: checked)
        return item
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
        if menuItem.action == #selector(runAction(_:)), let action = menuItem.representedObject as? Action, action.needsDriveBrowser {
            if let checked = action.checked { menuItem.state = checked(FlayerPreferencesStore.shared.value) ? .on : .off }
            guard let session, Self.mainWindowAcceptsDriveMenu() else { return false }
            guard session.ui.driveBrowserOnScreen(hasMedia: session.hasMedia) else { return false }
            if action.marksDriveItems {
                let target = session.driveBrowser.markMenu(in: session.driveBrowser.preferredVisibleEntries())
                menuItem.title = target.markWatched ? FL("标记为已看") : FL("标记为未看")
                return target.isEnabled
            }
            return true
        }
        if menuItem.action == #selector(runAction(_:)), let action = menuItem.representedObject as? Action, action.needsInspectorStage {
            guard let session else { return false }
            return Self.inspectorItemEnabled(hasMedia: session.hasMedia, isMiniMode: session.ui.isMiniMode)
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
