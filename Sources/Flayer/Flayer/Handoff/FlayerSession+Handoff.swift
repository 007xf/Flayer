import AppKit

// Where a recognised magnet link, .torrent file or share link is taken out of what would otherwise open as media.
// A recognised item is handed to `handoff` and never reaches `PlaybackCoordinator`.

extension FlayerSession {
    /// The coordinator the confirmation panel and the settings talk to. Created on first use with the live system seam.
    func makeHandoffCoordinator(_ injected: HandoffCoordinator? = nil) -> HandoffCoordinator {
        let coordinator = injected ?? HandoffCoordinator(system: LiveHandoffSystem(), preferences: attachedPreferences ?? FlayerPreferencesStore.shared)
        coordinator.prepareCloudWatch = { [weak self] target in
            guard target.kind == .cloudDrive else { return nil }
            return await self?.handoffArrivals.prepareCloudWatch()
        }
        coordinator.didHandOffPanSou = { [weak self] ids in
            self?.handoffArrivals.registerPanSouRequests(ids)
        }
        return coordinator
    }

    /// Call once at launch: starts watching the folder the user chose for finished downloads, if any, and shows the hand-off sheet
    /// whenever a request is waiting.
    func startHandoffWatching() {
        handoffArrivals.restoreFromPreferences()
        guard handoffPresenter == nil else { return }
        let presenter = HandoffSheetPresenter(
            coordinator: handoff, ui: ui, window: { [weak self] in self?.window }, panSouLog: { [weak self] in self?.panSouHandoffs },
            watchInfo: { [weak self] in
                guard let self else { return (nil, true) }
                let preferences = (self.attachedPreferences ?? FlayerPreferencesStore.shared).value
                return (self.handoffArrivals.cloudFolder?.url.lastPathComponent, preferences.handoffRemindsWhenDownloaded)
            },
            allowsPanSou: { [weak self] in (self?.attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsVod(.panSou) })
        handoffPresenter = presenter
        presenter.start()
    }

    /// A launch is one input, not one copy for the arguments and a second for expanded rows.
    func handingOffLaunchItems(in launch: LaunchOptions, origin: HandoffOrigin) -> LaunchOptions {
        guard !launch.handoffInputs.isEmpty else { return launch }
        lazy var cloud = self.handoff.cloudAvailable
        var items: [HandoffItem] = []
        var addresses = Set<URL>(), lists = Set<URL>()
        for input in launch.handoffInputs {
            switch input {
            case .item(let item): items.append(item)
            case .share(let text, let address, let playlist):
                guard cloud else { continue }
                let shares = HandoffRecogniser.recognise(in: text, cloudAvailable: true)
                guard !shares.isEmpty else { continue }
                items.append(contentsOf: shares)
                if let address { addresses.insert(address) }
                if let playlist { lists.insert(playlist) }
            }
        }
        handOff(HandoffRecogniser.uniqued(items), origin: origin)
        guard !addresses.isEmpty else { return launch }
        var options = launch
        options.files.removeAll { addresses.contains($0.url) }
        options.directItems.removeAll { addresses.contains($0) }
        if !lists.isEmpty {
            // Use the remaining expanded media. Reopening a raw list would reintroduce
            // its removed rows; treating another list as the only one would lose media.
            options.directItems.removeAll(where: PlaylistCodec.isPlaylistFile)
            options.playlistFiles.removeAll { lists.contains($0) }
        }
        return options
    }

    /// Takes magnet links, `.torrent` files and share links out of `request` and hands them off. `origin` is `.external` for a
    /// request that came from outside the app (Finder, the Dock, a second launch, a link): it always asks first, whatever the
    /// stored "without asking" choice says. Returns what is left to open, nil when nothing is. The splitting itself is
    /// `HandoffRecogniser.split(request:)`, the same for every entry point.
    func handingOffRecognisedItems(in request: FlayerOpenRequest, origin: HandoffOrigin = .inApp) -> FlayerOpenRequest? {
        let split = HandoffRecogniser.split(request: request, cloudAvailable: { self.handoff.cloudAvailable })
        handOff(split.items, invalidMagnets: split.invalidMagnets, origin: origin)
        return split.remaining
    }

    /// Submits `items` (asking first when `origin` is outside the app) and tells the user when a magnet link was not valid.
    func handOff(_ items: [HandoffItem], invalidMagnets: Int = 0, origin: HandoffOrigin) {
        if !items.isEmpty { handoff.submit(items, origin: origin) }
        else if invalidMagnets > 0 { ui.showOSD(FL("这不是有效的磁力链接"), symbol: "exclamationmark.triangle") }
    }

    /// Text that holds a magnet link (valid or not), or a share link while the cloud mode is available, goes to the hand-off (or is
    /// refused with a message), never to `LinkExtractor`: the tracker addresses inside it are not pages to open. Returns true when
    /// it took the text. `origin` is `.external` for text that comes from a web page: it always asks first.
    func takeHandoffText(_ text: String, origin: HandoffOrigin = .inApp) -> Bool {
        guard let split = handoffSplit(of: text) else { return false }
        applyTextOpening(.handoff(split), origin: origin)
        return true
    }

    /// What `takeHandoffText` would take out of `text`, nil when it would leave it alone. Asking does nothing: a field says with it
    /// what Return is going to do.
    func handoffSplit(of text: String) -> HandoffTextSplit? {
        let split = HandoffRecogniser.split(text: text, cloudAvailable: cloudModeMatters(for: text) && handoff.cloudAvailable)
        return split.tookSomething ? split : nil
    }

    /// Whether the cloud mode needs to be looked up for `text`: only a text that names the share host can hold a share link, so
    /// ordinary text never makes the system look for the cloud application.
    func cloudModeMatters(for text: String) -> Bool {
        text.range(of: HandoffRecogniser.shareHost, options: .caseInsensitive) != nil
    }

    /// `.torrent` files (by extension and a sniff of the first bytes), magnet URLs and, with `cloudAvailable`, share-link addresses
    /// split from the other files, order kept.
    nonisolated static func splitHandoffFiles(_ urls: [URL], cloudAvailable: Bool = false) -> (items: [HandoffItem], rest: [URL]) {
        let split = HandoffRecogniser.split(files: urls, cloudAvailable: cloudAvailable)
        return (split.items, split.rest)
    }
}
