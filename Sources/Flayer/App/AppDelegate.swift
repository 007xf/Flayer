import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: MainWindowController?
    private var flayerWindowController: FlayerWindowController?
    private var flayerSession: FlayerSession?
    /// The menu-bar item (新 Flayer frontend only); it follows 在菜单栏中显示 Flayer and plays no part in how long the app runs.
    private var statusItemController: FlayerStatusItemController?
    /// The running audio effects controller of the Flayer frontend; nil under `--classic-ui`.
    @MainActor var audioEffects: AudioEffectController? { flayerSession?.controller.commandRuntime?.mediaService?.audioEffects }
    private var settingsWindowController: SettingsWindowController?
    private var playInfoWindowController: PlayInfoWindowController?
    private var settingsObserver: NSObjectProtocol?
    private var openMediaObserver: NSObjectProtocol?
    @MainActor private(set) var externalOpenService: FlayerExternalOpenService?
    private var pendingOpenURLs: [URL] = []
    private var pendingLinkCount = 0
    private var pendingLinkOverflow = false
    private var startupOpensDrained = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Must precede MenuBuilder and AppState.shared: both read the real
        // application's stores before a window is constructed.
        if FlayerUITestEnvironment.requested {
            Task { @MainActor in await self.launchIsolatedUITest() }
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = MenuBuilder.buildMainMenu()
        Task { @MainActor in
            let app = AppState.shared
            let arguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
            if CLIParser.requestedHelp(in: arguments) { print(CLIHelp.helpText()); NSApp.terminate(nil); return }
            let options = CLIParser.parse(arguments: arguments)
            // Recovered switches: /new bypasses single-instance, /current forwards to the
            // running player (handled by the instance lock below).
            let singleInstance = (app.settings.settings.general.singleInstance || options.currentInstance) && !options.newInstance
            if !InstanceCoordinator.shared.acquire(singleInstance: singleInstance) {
                // The running instance parses the same command line in this directory and opens it as a local launch would.
                let urls = options.directItems.isEmpty ? options.files.map(\.url) + options.playlistFiles : options.directItems
                // Standard input ("-") belongs to this process and cannot be handed over.
                InstanceCoordinator.shared.forwardToRunningInstance(arguments: arguments.filter { $0 != "-" },
                                                                    directory: FileManager.default.currentDirectoryPath, urls: urls)
                NSApp.terminate(nil)
                return
            }
            BrowserCookieImport.sweepAbandonedImports()
            MPVNetworkCacheSession.app.prepareForApplication()
            DeepLXConfiguration.migrateLegacyToken()
            self.installSettingsObserver(arguments: arguments)
            self.installOpenMediaObserver(arguments: arguments)
            self.installPlayInfoObserver()
            // The legacy key monitor: one decision for both frontends, made from the real launch mode (the new interface routes every key
            // itself; the monitor is not even built there).
            let classicLaunch = SettingsWindowKind.forLaunch(arguments: arguments) == .classic
            HotkeyManager.installAtLaunch(classicUI: classicLaunch, enabled: app.settings.settings.hotkeys.enabled, monitor: app.hotkeyManager)
            if classicLaunch {
                let external = self.makeExternalOpenService { request in
                    // The classic UI retains its existing engine.
                    switch request.source {
                    case .url(let url):
                        if url.isFileURL { app.openFiles([url]) } else { app.openURL(url.absoluteString) }
                    case .files(let urls): app.openFiles(urls)
                    case .folder(let url), .playlist(let url): app.openFiles([url])
                    default: throw FlayerError(category: .unsupportedFormat, message: FL("经典界面不支持这种打开方式"))
                    }
                }
                external.onError = { app.osd($0.message) }
                self.externalOpenService = external
                NSApp.servicesProvider = external
                self.mainWindowController = MainWindowController(app: app)
                self.mainWindowController?.showWindow(nil)
                app.handleLaunchOptions(options)
                self.applyClipboardAndDeviceSwitches(app: app, options: options)
                NSApp.activate(ignoringOtherApps: true)
                self.scheduleFlayerUpdateCheck()
                self.enqueuePendingOpens(using: external)
                return
            }
            // New Flayer frontend: one PlaybackCoordinator owns playback; the classic
            // AppState only lends its playlist/library stores and settings window.
            let coordinator = PlaybackCoordinator(app: app, configuration: .init(persistHistory: FlayerPreferencesStore.shared.value.persistHistory))
            // 规范 10 §5.2: the ended card counts down five seconds before the next item.
            coordinator.configuration.autoAdvanceDelay = 5
            let session = FlayerSession(controller: coordinator, clearClassicRecentURLs: { app.clearRecentURLs(announce: false) })
            self.flayerSession = session
            FlayerPreferencesStore.shared.attach(to: session)
            FlayerKeyBindings.shared.load(entries: session.commandEntries)
            session.onShowSettings = { [weak session] pane in
                guard let session else { return }
                FlayerSettingsWindowController.show(pane: pane, session: session)
            }
            // Outside opens go through the session like the menus do: open preferences
            // (autoplay, resume, live quality) apply and failures reach the error card.
            // The question for flayer:// links and Services-menu addresses is installed before anything can be drained, and held until
            // the player window exists (a link may have launched the app).
            let linkLaunch = FlayerLinkLaunch.begin()
            let flayerExternal = self.makeExternalOpenService { [weak session] request in
                guard let session else { throw CancellationError() }
                try await session.openForBatch(request)
            }
            flayerExternal.onError = { session.ui.showOSD($0.message, symbol: "exclamationmark.triangle") }
            // Magnet links from flayer:// links and the Services menu are handed to another application (always after asking).
            flayerExternal.handoff = session.handoff
            session.startHandoffWatching()
            self.externalOpenService = flayerExternal
            NSApp.servicesProvider = flayerExternal
            InstanceCoordinator.shared.openHandler = { options in
                self.showMainWindow()
                session.applyLaunchActions(options, openedMedia: session.openLaunchFiles(options, handoffOrigin: .external), handoffOrigin: .external)
            }
            // The home screen's launch moment is skipped when this launch brings something to open.
            FlayerLaunchState.launchCarriesItems = FlayerLaunchMoment.launchCarriesItems(
                options: options, pendingURLs: self.pendingOpenURLs, reopensLastFile: FlayerPreferencesStore.shared.value.reopenLastOnLaunch)
            let controller = FlayerWindowController(session: session)
            self.flayerWindowController = controller
            controller.showWindow(nil)
            // 显示 Flayer 窗口 takes the same path as a Dock click: showMainWindow().
            let statusItem = FlayerStatusItemController(session: session, bringForward: { [weak self] in
                MainActor.assumeIsolated { self?.showMainWindow() }
            })
            statusItem.start()
            self.statusItemController = statusItem
            // Optional observation on the unchanged production launch path.
            // A state-file-only run still initializes AppState and normal stores.
            FlayerUITestSupport.start(session: session)
            // 启动时打开上次的文件 is decided with the action switches, which it must not suppress.
            let opened = session.openLaunchFiles(options)
            session.applyLaunchActions(options, openedMedia: opened || self.hasPendingDirectOpens,
                                       reopeningLast: FlayerPreferencesStore.shared.value.reopenLastOnLaunch)
            NSApp.activate(ignoringOtherApps: true)
            self.scheduleFlayerUpdateCheck()
            linkLaunch.finish(window: controller.window) { self.enqueuePendingOpens(using: flayerExternal) }
            HelperComponentUpdater.scheduleWeeklyCheck(enabled: FlayerPreferencesStore.shared.value.componentUpdateWeeklyCheck)
            HelperComponentUpdater.scheduleBundledReconciliation()
        }
    }

    @MainActor private func launchIsolatedUITest() async {
        guard let root = FlayerUITestEnvironment.rootURL, let defaults = FlayerUITestEnvironment.defaults else {
            fputs("Flayer GUI test root is invalid or inaccessible.\n", stderr)
            exit(78)
        }
        let arguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
        guard !arguments.contains("--classic-ui") else {
            fputs("The classic UI does not support isolated GUI test startup.\n", stderr)
            exit(78)
        }
        NSApp.setActivationPolicy(.regular)
        let persistHistory = FlayerPreferencesStore.shared.value.persistHistory
        let coordinator = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: persistHistory, playbackRangeStorageURL: root.appendingPathComponent("04 区间.json")),  // l10n-ignore
            playlist: PlaylistStore(fileURL: root.appendingPathComponent("02 播放列表.json"), defaults: defaults, persistHistory: persistHistory),  // l10n-ignore
            library: MediaLibrary(databaseURL: root.appendingPathComponent("03 媒体库.sqlite")), commandDefaults: defaults)  // l10n-ignore
        coordinator.commandRuntime?.shaderFolderOverride = root.appendingPathComponent("06 自定义着色器", isDirectory: true)  // l10n-ignore
        for (kind, name) in [(FlayerSystemCommandService.CaptureKind.image,"图片"),(.video,"视频"),(.audio,"音频")] {  // l10n-ignore
            let folder = root.appendingPathComponent("05 测试输出", isDirectory: true).appendingPathComponent(name, isDirectory: true)  // l10n-ignore
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            coordinator.commandRuntime?.systemService?.setCaptureFolder(kind, folder)
        }
        // Keep the real, cancellable countdown. Only final execution is replaced.
        coordinator.commandRuntime?.systemService?.powerExecutor = { FlayerUITestSupport.recordPower($0) }
        coordinator.commandRuntime?.systemService?.terminate = { FlayerUITestSupport.recordPower(.exit) }
        let session = FlayerSession(controller: coordinator)
        flayerSession = session
        FlayerPreferencesStore.shared.attach(to: session)
        FlayerKeyBindings.shared.load(entries: session.commandEntries)
        session.onShowSettings = { [weak session] pane in
            guard let session else { return }
            FlayerSettingsWindowController.show(pane: pane, session: session)
        }
        let linkLaunch = FlayerLinkLaunch.begin()
        let external = makeExternalOpenService { [weak session] request in
            guard let session else { throw CancellationError() }
            try await session.openForBatch(request)
        }
        external.onError = { [weak session] in session?.ui.showOSD($0.message, symbol: "exclamationmark.triangle") }
        // As in a normal launch: links and the Services menu hand magnet links off, and the sheet can appear.
        external.handoff = session.handoff
        session.startHandoffWatching()
        externalOpenService = external; NSApp.servicesProvider = external
        let window = FlayerWindowController(session: session)
        flayerWindowController = window
        window.showWindow(nil)
        FlayerUITestSupport.start(session: session)
        let options = CLIParser.parse(arguments: arguments)
        session.applyLaunchActions(options, openedMedia: session.openLaunchFiles(options) || hasPendingDirectOpens)
        NSApp.activate(ignoringOtherApps: true)
        linkLaunch.finish(window: window.window) { enqueuePendingOpens(using: external) }
    }

    @MainActor private func makeExternalOpenService(
        open: @escaping FlayerExternalOpenService.OpenHandler
    ) -> FlayerExternalOpenService {
        FlayerExternalOpenService(
            rememberedHosts: { FlayerPreferencesStore.shared.value.rememberedLinkHosts },
            rememberHost: { FlayerPreferencesStore.shared.rememberLinkHost($0) },
            open: open
        )
    }

    /// Launch-time URLs that open media without a decision. A flayer:// link may still be
    /// cancelled or refused, so it must not suppress reopen-last or the launch actions.
    private var hasPendingDirectOpens: Bool {
        pendingOpenURLs.contains { $0.scheme?.lowercased() != "flayer" }
    }

    @MainActor @discardableResult
    private func enqueuePendingOpens(using service: FlayerExternalOpenService) -> Task<Void, Never>? {
        let urls = pendingOpenURLs
        let overflow = pendingLinkOverflow
        pendingOpenURLs.removeAll()
        pendingLinkCount = 0
        pendingLinkOverflow = false
        startupOpensDrained = true
        let task = urls.isEmpty ? nil : service.enqueue(urls)
        if overflow { service.reportLinkOverflow() }
        return task
    }

    @MainActor private func scheduleFlayerUpdateCheck() {
        Task { await FlayerUpdateChecker.shared.checkAutomaticallyIfDue() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated {
            if startupOpensDrained, !FlayerUITestEnvironment.requested { scheduleFlayerUpdateCheck() }
        }
    }

    /// Recovered CLI switches that map to host capabilities: /clipboard reads the
    /// pasteboard; TV/DVD/camera device switches are reported as unsupported.
    @MainActor
    private func applyClipboardAndDeviceSwitches(app: AppState, options: LaunchOptions) {
        if options.fromClipboard,
           let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            app.openURL(text)
        }
        if options.dvd { app.osd("DVD device playback is not supported") }
        if options.cdDrive != nil { app.osd("CD/DVD drives are not supported") }
        if options.camera { app.osd("Camera capture devices are not supported") }
        if options.analogTVChannel != nil || options.digitalTVChannel != nil {
            app.osd("TV tuner playback is not supported")
        }
    }

    private func installPlayInfoObserver() {
        NotificationCenter.default.addObserver(
            forName: .flayerShowPlayInfo, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.playInfoWindowController == nil {
                    self?.playInfoWindowController = PlayInfoWindowController(app: AppState.shared)
                }
                self?.playInfoWindowController?.showWindow(nil)
                self?.playInfoWindowController?.window?.makeKeyAndOrderFront(nil)
                self?.playInfoWindowController?.refresh()
            }
        }
    }

    private func installSettingsObserver(arguments: [String]) {
        let router = SettingsWindowRouter(
            kind: SettingsWindowKind.forLaunch(arguments: arguments),
            // Same call as the menu item and Command-comma. Without a session nothing opens:
            // a window of the other kind must never appear.
            showFlayer: { [weak self] in self?.flayerSession?.onShowSettings?(nil) },
            showClassic: { [weak self] in
                if self?.settingsWindowController == nil {
                    self?.settingsWindowController = SettingsWindowController(app: AppState.shared)
                }
                self?.settingsWindowController?.showWindow(nil)
                self?.settingsWindowController?.window?.makeKeyAndOrderFront(nil)
            })
        settingsObserver = router.install()
    }

    private func installOpenMediaObserver(arguments: [String]) {
        let router = OpenMediaRouter(
            kind: OpenMediaDialogKind.forLaunch(arguments: arguments),
            // Same call as the Open menu item (Command-O). Without a session nothing opens.
            showFlayer: { [weak self] in self?.flayerSession?.presentOpenPanel() },
            // Same call as the legacy Open menu item.
            showClassic: { AppState.shared.openFilePanel() })
        openMediaObserver = router.install()
    }

    /// The player window may have been closed; anything opened from outside must be seen.
    @MainActor func showMainWindow() {
        FlayerLaunchState.windowReopened = true
        if let controller = flayerWindowController {
            controller.showWindow(nil)
            FlayerWindowRaise.raise(controller.window)
        } else {
            mainWindowController?.showWindow(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Dock click with no window left open: bring the player back.
        if !flag { MainActor.assumeIsolated { showMainWindow() } }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            if let externalOpenService, startupOpensDrained {
                externalOpenService.enqueue(urls)
                showMainWindow()
            } else {
                // Launch Services may deliver URLs before didFinishLaunching.
                // Apply the same link cap until the validated router is ready.
                for url in urls {
                    if url.scheme?.lowercased() == "flayer" {
                        guard pendingLinkCount < FlayerExternalOpenService.maximumPendingLinks else {
                            pendingLinkOverflow = true
                            continue
                        }
                        pendingLinkCount += 1
                    }
                    pendingOpenURLs.append(url)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let session = flayerSession else { return .terminateNow }
            if FlayerPreferencesStore.shared.value.confirmQuitWhilePlaying, session.isPlaybackRunning {
                let alert = NSAlert()
                alert.messageText = FL("正在播放，确定退出 Flayer？")
                alert.informativeText = FL("播放位置会被记住，下次可以从这里继续。")
                alert.addButton(withTitle: FL("退出"))
                alert.addButton(withTitle: FL("取消"))
                guard alert.runModal() == .alertFirstButtonReturn else {
                    FlayerLanguageChoice.cancelPendingRelaunch()
                    return .terminateCancel
                }
            }
            // A Jellyfin/Emby stream tells its server that playback stopped (bounded wait).
            guard session.mediaServer.active != nil else { return .terminateNow }
            Task { @MainActor in
                await session.finishMediaServerStreamBeforeQuit()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        defer { MPVNetworkCacheSession.app.finish() }
        MainActor.assumeIsolated { statusItemController?.stop() }
        // A language relaunch waits for this exit; the quit can no longer be cancelled.
        MainActor.assumeIsolated { _ = FlayerLanguageChoice.confirmPendingRelaunch() }
        if FlayerUITestEnvironment.requested {
            MainActor.assumeIsolated {
                if let session = flayerSession {
                    FlayerPreferencesStore.shared.captureRuntimeState()
                    session.controller.close()
                    session.controller.playlist.flush()
                    session.controller.library.close()
                }
                FlayerUITestSupport.stop()
            }
            if ProcessInfo.processInfo.environment["FLAYER_UI_TEST_KEEP_DEFAULTS"] != "1" {
                FlayerUITestEnvironment.removeOwnDefaultsDomain()
            }
            return
        }
        // AppKit exits as soon as this returns: a Task scheduled here would never run.
        MainActor.assumeIsolated {
            FlayerPreferencesStore.shared.captureRuntimeState()
            // The resume position, under Flayer's history setting (flushAll below no longer writes it).
            flayerSession?.controller.flushResumePosition()
            // Whatever skipped applicationShouldTerminate, and a request still downloading its
            // subtitles (its task does not run again): the subtitle files go now.
            flayerSession?.discardMediaServerPreparation()
            flayerSession?.finishMediaServerStream()
            AppState.shared.flushAll()
            InstanceCoordinator.shared.release()
        }
    }
}

extension Notification.Name {
    static let flayerShowSettings = Notification.Name("app.flayer.showSettings")
    static let flayerShowOpenPanel = Notification.Name("app.flayer.showOpenPanel")
    static let flayerShowAbout = Notification.Name("app.flayer.showAbout")
    static let flayerShowPlayInfo = Notification.Name("app.flayer.showPlayInfo")
}
