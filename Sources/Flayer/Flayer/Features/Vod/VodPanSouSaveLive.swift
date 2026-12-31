import AppKit

extension VodPanSouSaveCenter {
    static let slot = FlayerSessionSlotKey<VodPanSouSaveCenter>("vod.panSouSaves")
}

extension FlayerSession {
    /// The saves of this session; built when first read. Building it asks nobody and opens nothing.
    var panSouSaves: VodPanSouSaveCenter { slots.value(for: VodPanSouSaveCenter.slot, orInsert: { VodPanSouSaveCenter(hooks: .live(self)) }) }
}

/// Whether the player window is closed. Closing only hides it: the page stays in it and is told nothing. In the Dock, or with Flayer
/// hidden, it is not closed.
@MainActor final class VodPanSouPlayerWindow {
    private let window: () -> NSWindow?
    private var wasClosed = false
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}
    /// It can come back without becoming the key window.
    var isClosed: Bool { wasClosed && window()?.isVisible != true }

    init(_ window: @escaping () -> NSWindow?) {
        self.window = window
        observe(NSWindow.willCloseNotification) { $0.wasClosed = true; $0.onClose() }
        // A sheet that ends with the window can make it the key window for the last time while it closes, hence the look afterwards.
        observe(NSWindow.didBecomeKeyNotification) { watch in
            Task { if watch.window()?.isVisible == true { watch.wasClosed = false } }
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func observe(_ name: Notification.Name, _ act: @escaping @MainActor (VodPanSouPlayerWindow) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            let subject = (note.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let window = self.window(), subject == ObjectIdentifier(window) else { return }
                act(self)
            }
        })
    }
}

extension FlayerTextDialog {
    /// The question for the passcode of a share; `wrong` after QuarkFS refused one.
    static func pansouPasscode(wrong: Bool, finish: @escaping (String?) -> Void) -> Self {
        .init(title: VodPanSouSaveText.passcodeTitle, message: VodPanSouSaveText.passcodeMessage, symbol: "key", initial: "",
              validate: { VodPanSouShare.allowsPasscode($0) ? nil : VodPanSouSaveText.passcodeProblem },
              problem: wrong ? VodPanSouSaveText.passcodeWrong : nil, finish: finish)
    }
}

extension VodPanSouFolderSheet {
    /// Opens the folder window and stops its browser as soon as `FlayerDialog.run` returns, whatever the result.
    @MainActor static func choose(root: VodPanSouDestination, remembered: VodPanSouDestination?,
                                  service: any QuarkFSSaveServing, window: NSWindow?,
                                  presented: ((NSPanel) -> Void)? = nil) async -> VodPanSouFolderChoice {
        var browser: VodPanSouFolderBrowser?
        let choice: VodPanSouFolderChoice? = await FlayerDialog.run(window: window, presented: presented) { finish in
            let created = VodPanSouFolderBrowser(root: root, remembered: remembered, service: service, size: FlayerFileFacts.size, finish: { finish($0) })
            let rows = VodPanSouFolderForm.listRows(for: created.listing,
                                                    screenHeight: VodPanSouFolderForm.room(in: window))
            created.reload()
            browser = created
            return VodPanSouFolderSheet(browser: created, rows: rows)
        }
        browser?.stop()
        return choice ?? .cancelled
    }
}

extension VodPanSouSaveHooks {
    /// The session owns the centre, so everything here holds the session weakly.
    static func live(_ session: FlayerSession) -> Self {
        let player = VodPanSouPlayerWindow { [weak session] in session?.window }
        return .init(
            service: { [weak session] in session?.vodPanSou.saveService },
            client: { [weak session] in
                guard let session else { throw VodPanSouError.disabled }
                return try session.vodPanSou.client()
            },
            rememberedFolder: { [weak session] in (session?.attachedPreferences ?? .shared).value.vodPanSouSaveFolder?.destination },
            rememberFolder: { [weak session] in (session?.attachedPreferences ?? .shared).value.vodPanSouSaveFolder = $0.map(VodPanSouSavedFolder.init) },
            askPasscode: { [weak session] wrong in
                await FlayerDialog.run(window: session?.window) { finish in
                    FlayerTextDialog.pansouPasscode(wrong: wrong, finish: finish)
                }
            },
            chooseFolder: { [weak session] root, remembered, service in
                await VodPanSouFolderSheet.choose(root: root, remembered: remembered, service: service, window: session?.window)
            },
            confirm: { [weak session] review in await VodPanSouSaveSheet.ask(review, window: session?.window) },
            notify: { [weak session] in session?.ui.showOSD($0, symbol: "externaldrive", ignoringSetting: $1) },
            hasMediaOpen: { [weak session] in session?.filmIsHere ?? false },
            size: FlayerFileFacts.size,
            display: { VodPanSouRules.display($0, secrets: $1, fallback: $2) },
            playback: .live(session),
            isPlayerClosed: { player.isClosed },
            onPlayerClose: { player.onClose = $0 })
    }
}

extension VodPanSouPlaybackHooks {
    /// Looks only; QuarkFS is never started from here.
    static func quarkFSAnswers() async -> Bool {
        let bridge = QuarkFSBridge()
        bridge.refresh()
        switch await Task.detached(operation: { bridge.status() }).value {
        case .available, .availableLegacy: return true
        case .notInstalled, .needsSetup, .notRunning, .webDAVStopped, .portTaken: return false
        }
    }

    static func live(_ session: FlayerSession, drives: RemoteDriveRegistry = .live, isConnected: @escaping () async -> Bool = quarkFSAnswers) -> Self {
        /// Nil as well when Flayer has no credentials for the server: a file from there must never be opened as a plain address.
        func base() -> URL? {
            guard let root = drives.provider(id: VodPanSouSavePlan.driveID)?.rootFolder.url,
                  drives.driveID(of: root) == VodPanSouSavePlan.driveID else { return nil }
            return root
        }
        return .init(
            base: base,
            isConnected: isConnected,
            hasDriveFileOpen: { [weak session] in
                guard let session else { return false }
                if let source = session.controller.originalSource { return VodPanSouSavePlan.isServed(source.url, driveID: source.driveID, base: base()) }
                guard session.isOpening, case .url(let url)? = session.controller.lastOpenRequest?.source else { return false }
                return VodPanSouSavePlan.isServed(url, driveID: nil, base: base())
            },
            openingMark: { [weak session] in
                let mark = session?.openingMark
                return { [weak session] in mark.map { session?.isStill($0) ?? false } ?? false }
            },
            close: { [weak session] in session?.controller.close() },
            released: { [weak session] in await session?.controller.waitForRemoteCacheReleases() },
            pause: { try await Task.sleep(for: $0) },
            refresh: { [weak session] in
                guard let service = session?.vodPanSou.saveService else { throw QuarkFSSaveError.unavailable(.notInstalled) }
                return try await service.refreshCache()
            },
            // The page waits for the answer, so it gets the time of a folder the user opens: the look in passing (`listIfReady`) gives up after
            // two seconds, too soon right after a refresh. That kind of listing would start QuarkFS, so it is only used while QuarkFS answers.
            list: {
                guard await isConnected() else { return nil }
                return try? await drives.provider(id: VodPanSouSavePlan.driveID)?.list(.init(url: $0))
            },
            open: { [weak session] entries, index in
                guard let session, let drive = drives.provider(id: VodPanSouSavePlan.driveID) else { return }
                let queue = entries.map(drive.stableSource(for:))
                session.controller.playlist.load(sources: queue)
                session.controller.playlist.setCurrent(queue[index])
                session.open(.init(source: .url(queue[index].url), startTime: nil))
            })
    }
}
