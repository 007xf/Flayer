import AppKit

/// Window-level operations requested by catalog commands; performed by the window controller.
enum FlayerWindowCommand {
    case minimize
    case toggleMini
    case videoScale(Double)
    case maximize
    case toggleMaximize
    case maximizeCoveringMenuBar
    case borderlessFit
    case customSize
    case promptCustomSize
    case fullscreen(stretch: Bool)
    case resizeStep(Double)
    case move(dx: CGFloat, dy: CGFloat)
    case center
    case corner(Int)            // 0 ↖ 1 ↗ 2 ↙ 3 ↘
    case contentSize(CGSize)
    case toggleDesktopMode
    case applyTopmost
    case applyOpacity
    case newInstance([URL])
    /// Takes keyboard focus off chrome controls so the player keys work again.
    case resignControlFocus
}

/// Catalog presentation commands (requestPresentation and frontend.*).
/// Every handled command returns true only after it actually acted.
extension FlayerSession {
    func handleCatalogPresentation(_ id: FlayerCommandID) -> Bool {
        guard let record = controller.commandRuntime?.catalog.record(for: id), let action = record.action else { return false }
        let key = record.sourceKey ?? ""
        let parameter = action.parameter ?? ""
        if action.name == "requestPresentation" { return handleLegacyPresentation(key) }
        guard let kind = FlayerFrontendCatalogAction(catalogName: action.name) else { return false }
        switch kind {
        case .preferredOpen:
            if let value = FlayerPreferredOpen(rawValue: parameter) { ui.options.preferredOpen = value; performPreferredOpen() }
        case .quickSearch:
            ui.overlay = .quickSearch(FlayerQuickSearchScope(rawValue: parameter) ?? .files)
        case .hideCursorWhilePlaying:
            ui.options.hideCursorWhilePlaying.toggle()
        case .subtitleBrowser:
            ui.overlay = .subtitleBrowser
        case .manualSubtitle:
            promptManualSubtitle()
        case .configManager:
            onShowSettings?(.advanced)
        case .language:
            onShowSettings?(.general)
        case .topmost:
            if parameter == "toggle" {
                ui.options.topmost = ui.options.topmost == .off ? .always : .off
            } else if let mode = FlayerTopmostMode(rawValue: parameter) {
                ui.options.topmost = ui.options.topmost == mode ? .off : mode
            }
            onWindowCommand?(.applyTopmost)
            ui.showOSD(topmostText(ui.options.topmost), symbol: "pin")
        case .ignoreDefaultShortcuts:
            ui.options.ignoreDefaultShortcuts.toggle()
            ui.showOSD(ui.options.ignoreDefaultShortcuts ? FL("已忽略默认快捷键（自定义快捷键仍有效）") : FL("已恢复默认快捷键"), symbol: "keyboard")
        case .favoritesShowResume:
            ui.options.favoritesShowResume.toggle()
        case .trackpadGestures:
            ui.options.trackpadGestures.toggle()
            ui.showOSD(ui.options.trackpadGestures ? FL("触控板手势已开启") : FL("触控板手势已关闭"), symbol: "hand.draw")
        case .osd:
            switch parameter {
            case "osdInfo": ui.options.osdMessages.toggle()
            case "playbackInfo": ui.options.playbackInfoOverlay.toggle()
            default: ui.options.briefInfo.toggle()
            }
        case .homepage:
            FlayerAboutPanel.show()
        case .checkUpdates:
            showVersionAlert()
        case .desktopMode:
            onWindowCommand?(.toggleDesktopMode)
        case .windowSize:
            let parts = parameter.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 { onWindowCommand?(.contentSize(CGSize(width: parts[0], height: parts[1]))) }
        case .newInstance:
            let selected = controller.playlist.items.filter { ui.playlistSelection.contains($0.id) }.map(\.url)
            let urls = selected.isEmpty ? (model.media?.sourceURL.map { [$0] } ?? []) : selected
            onWindowCommand?(.newInstance(urls))
        case .share:
            shareCurrentMedia()
        case .liveBrowser:
            LiveBrowserWindowController.show(session: self)
        case .liveOpen:
            presentLive()
        case .miniMode:
            onWindowCommand?(.toggleMini)
        case .translate:
            ui.overlay = .translate
        case .sceneBrowser:
            ui.overlay = .sceneBrowser(FlayerSceneSource(rawValue: parameter) ?? .time)
        case .favorites:
            ui.overlay = .favorites
        case .rememberPosition:
            FlayerPreferencesStore.shared.value.resumePlayback.toggle()
            ui.showOSD(FlayerPreferencesStore.shared.value.resumePlayback ? FL("记忆播放位置：开") : FL("记忆播放位置：关"), symbol: "clock.arrow.circlepath")
        }
        return true
    }

    /// Check marks for frontend-owned commands (nil = not a frontend toggle).
    func frontendChecked(_ id: FlayerCommandID) -> Bool? {
        guard let record = controller.commandRuntime?.catalog.record(for: id), let action = record.action else { return nil }
        let parameter = action.parameter ?? ""
        let o = ui.options
        switch action.name {
        case "frontend.preferredOpen": return o.preferredOpen.rawValue == parameter
        case "frontend.hideCursorWhilePlaying": return o.hideCursorWhilePlaying
        case "frontend.language": return true
        case "frontend.topmost": return parameter == "toggle" ? o.topmost != .off : o.topmost.rawValue == parameter
        case "frontend.ignoreDefaultShortcuts": return o.ignoreDefaultShortcuts
        case "frontend.favoritesShowResume": return o.favoritesShowResume
        case "frontend.trackpadGestures": return o.trackpadGestures
        case "frontend.osd":
            switch parameter {
            case "osdInfo": return o.osdMessages
            case "playbackInfo": return o.playbackInfoOverlay
            default: return o.briefInfo
            }
        case "frontend.desktopMode": return ui.isDesktopMode
        case "frontend.miniMode": return ui.isMiniMode
        case "frontend.rememberPosition": return FlayerPreferencesStore.shared.value.resumePlayback
        case "requestPresentation":
            switch record.sourceKey ?? "" {
            case "101_0_9_9_7_0", "111_0_10_0": return o.playlistStyle == 0
            case let k where k.hasPrefix("101_0_9_9_7_") || k.hasPrefix("111_0_10_"):
                guard let last = k.split(separator: "_").last.flatMap({ Int($0) }) else { return nil }
                if (1...6).contains(last) { return o.playlistStyle == last + 1 }
                if last == 9 { return o.playlistWideThumbnails }
                return nil
            case "101_0_9_21": return o.seekbarShowsTime
            case "101_0_9_22": return o.seekbarShowsThumbnail
            case "101_0_9_23": return o.seekbarShowsMarkers
            case "101_0_14_7": return o.chromeAutoHide
            case "101_0_14_8": return o.fullscreenKeepsVideoClear
            case "101_0_14_10": return o.keepVideoInterfaceForAudio
            case "101_0_14_11": return o.separateWindowFramesForAudio
            case "101_0_19_1": return ui.isMiniMode
            case "101_0_19_14", "101_0_19_15", "101_0_19_16": return ui.isFullscreen
            default: return nil
            }
        default: return nil
        }
    }

    // MARK: - Legacy classic presentation leaves

    private func handleLegacyPresentation(_ key: String) -> Bool {
        guard let route = FlayerLegacyPresentationRoute(key: key) else { return false }
        switch route {
        case .favorites: ui.overlay = .favorites
        case .inspector(let tab): ui.inspectorTab = tab; ui.inspectorVisible = true
        case .scene(let source): ui.overlay = .sceneBrowser(source)
        case .selectAll:
            ui.playlistSelection = Set(controller.playlist.items.map(\.id))
            ui.inspectorTab = .playlist; ui.inspectorVisible = true
        case .invertSelection:
            ui.playlistSelection = Set(controller.playlist.items.map(\.id)).subtracting(ui.playlistSelection)
            ui.inspectorTab = .playlist; ui.inspectorVisible = true
        case .playlistStyle(let value):
            ui.options.playlistStyle = value
            ui.inspectorTab = .playlist; ui.inspectorVisible = true
        case .clearThumbnailCache:
            switch home.clearThumbnailCaches() {
            case .success: ui.showOSD(FL("已清除缩略图缓存，将重新生成"), symbol: "photo")
            case .failure: ui.showOSD(FL("后端操作失败，请重试"), symbol: "exclamationmark.triangle")
            }
            ui.inspectorTab = .playlist; ui.inspectorVisible = true
        case .option(let option):
            option.toggle(ui)
            if option == .playlistWideThumbnails { ui.inspectorTab = .playlist; ui.inspectorVisible = true }
        case .settings(let pane): onShowSettings?(pane)
        case .opacityCycle:
            let steps = [1.0, 0.9, 0.8, 0.7, 0.6]
            let index = steps.firstIndex { abs($0 - ui.options.windowOpacity) < 0.01 } ?? 0
            ui.options.windowOpacity = steps[(index + 1) % steps.count]
            onWindowCommand?(.applyOpacity)
            ui.showOSD(FL("窗口不透明度 \(Int(ui.options.windowOpacity * 100))%"), symbol: "circle.lefthalf.filled")
        case .window(let command): onWindowCommand?(command)
        case .edit(let action): NSApp.sendAction(action.selector, to: nil, from: nil)
        case .properties:
            if let url = controller.playlist.items.first(where: { ui.playlistSelection.contains($0.id) })?.url ?? model.media?.sourceURL {
                ui.overlay = .properties(url)
            } else { return false }
        case .hideInspector: ui.inspectorVisible = false
        }
        return true
    }

    // MARK: - Helpers

    func performPreferredOpen() {
        switch ui.options.preferredOpen {
        case .file: presentOpenPanel()
        case .url: presentURL()
        case .folder: presentOpenPanel(folders: true)
        case .search: ui.overlay = .quickSearch(.files)
        }
    }

    private func topmostText(_ mode: FlayerTopmostMode) -> String {
        switch mode {
        case .off: return FL("取消置顶")
        case .always: return FL("总在最前端")
        case .playing: return FL("播放时总在最前端")
        case .fullscreen: return FL("全屏时总在最前端")
        }
    }

    private func promptManualSubtitle() {
        let alert = NSAlert()
        alert.messageText = FL("手动输入字幕")
        alert.informativeText = FL("输入的文字会显示在画面下方；留空并确定可清除。")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = ui.manualSubtitle ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: FL("显示", context: "show"))
        let cancel = alert.addButton(withTitle: FL("取消"))
        cancel.keyEquivalent = "\u{1b}"
        cancel.keyEquivalentModifierMask = []
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        ui.manualSubtitle = text.isEmpty ? nil : text
    }

    private func showVersionAlert() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? AppInfo.version
        let build = info?["CFBundleVersion"] as? String ?? AppInfo.build
        let alert = NSAlert()
        alert.messageText = FL("Flayer \(version)（\(build)）")
        alert.informativeText = FL("这是本地构建版本。Flayer 不内置自动更新或联网检查，更新请重新构建或安装新的发行包。")
        alert.addButton(withTitle: FL("好"))
        alert.runModal()
    }

    private func shareCurrentMedia() {
        guard let url = model.media?.sourceURL, let view = window?.contentView else {
            ui.showOSD(FL("没有可共享的媒体"), symbol: "square.and.arrow.up"); return
        }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: NSRect(x: view.bounds.midX, y: view.bounds.maxY - 60, width: 1, height: 1), of: view, preferredEdge: .minY)
    }
}
