import Foundation

/// The pure rules of the offline grant of a WebDAV server: which servers take part, which addresses may be exported from.
enum OfflineGrantRules {
    /// The grant row of the add form and of the settings list: only while offline prefetch is on, and never for PikPak (a cloud service,
    /// not a server of the user's own).
    static func rowIsPresent(offlineOn: Bool, isPikPak: Bool) -> Bool { offlineOn && !isPikPak }

    /// Whether files may be stored from a server at this address (the form's text): the backend's own rule, decided before anything is saved.
    /// https, or http on this machine's loopback address; no user name or password in the address, no query, no encoded separators; a user name
    /// needs https. `userName` is the sign-in name the form carries.
    static func addressAllowsExport(_ text: String, userName: String = "") -> Bool {
        guard let url = try? FlayerWebDAVServer.validatedBaseURL(text) else { return false }
        return allowsExport(baseURL: url, userName: userName)
    }

    static func allowsExport(baseURL: URL, userName: String = "") -> Bool {
        let user = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OfflinePersonalFileSource.clean(baseURL), !WebDAVClient.hasEncodedSeparatorOrDot(baseURL) else { return false }
        guard user.isEmpty || baseURL.scheme?.lowercased() == "https" else { return false }
        return !user.contains(":") && user.utf8.count <= 256
    }

    /// The saved server an episode address lies in (PikPak is left out).
    static func server(containing url: URL, in servers: [FlayerWebDAVServer]) -> FlayerWebDAVServer? {
        servers.first { !$0.isPikPak && WebDAVClient.isInside(url, base: $0.baseURL) }
    }

    /// What the settings row of one saved server shows.
    enum RowState: Equatable {
        /// No row: offline prefetch is off, or the server is PikPak.
        case absent
        /// The switch and its caption; `isOn` is the saved choice.
        case switchRow(isOn: Bool)
        /// The address cannot be exported from: a disabled, off switch and the https note.
        case needsHTTPS
    }

    static func rowState(offlineOn: Bool, server: FlayerWebDAVServer, isGranted: Bool) -> RowState {
        guard rowIsPresent(offlineOn: offlineOn, isPikPak: server.isPikPak) else { return .absent }
        guard allowsExport(baseURL: server.baseURL, userName: server.userName) else { return .needsHTTPS }
        return .switchRow(isOn: isGranted)
    }

    /// What the add form shows under the password field.
    enum FormState: Equatable {
        case absent
        /// The switch is usable (on or off).
        case available
        /// The address is not https (or loopback): the switch is disabled and off, and the note is a warning.
        case needsHTTPS
    }

    static func formState(offlineOn: Bool, isPikPak: Bool, address: String, userName: String) -> FormState {
        guard rowIsPresent(offlineOn: offlineOn, isPikPak: isPikPak) else { return .absent }
        // Nothing is typed yet: the switch is usable and no warning shows before the person has written an address.
        if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .available }
        return addressAllowsExport(address, userName: userName) ? .available : .needsHTTPS
    }

    /// The text of an error from writing the grant.
    static func reason(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }

    /// Whether the saved server gets the grant: the switch is on, the row is there and the address qualifies.
    static func formWantsGrant(isOn: Bool, state: FormState) -> Bool { isOn && state == .available }
}

/// The session's one holder of the offline episodes service and its jobs. Built only when the offline feature is first used; a switched-off
/// feature, a local file and a server without a grant never build the service.
@MainActor @Observable final class OfflineEpisodesController {
    /// One run of `retainNext` for a series: how far it is and what it could not store. It stays after it ended, until the next run, so
    /// the popover can still say what was skipped.
    struct Job: Equatable {
        var id: UUID
        var titleKey: String
        var selected = 0
        /// Episodes that are finished (stored, already there or skipped).
        var done = 0
        var skipped: [OfflineEpisodeError] = []
        var isRunning = true
        /// The run ended with this error before or between episodes (not a cancel).
        var failure: OfflineEpisodeError?

        /// The reason shown for "N episodes were not stored": the first skip, else the failure.
        var firstReason: OfflineEpisodeError? { skipped.first ?? failure }
    }

    /// A stored copy that can play: the identity and the service that holds it.
    struct Copy { let service: OfflineEpisodeService; let identity: OfflineEpisodeIdentity }

    private(set) var job: Job?
    /// The series whose run could not start because another series was fetching.
    private(set) var busyTitleKeys: Set<String> = []
    /// A change counter: the sheet and the popover read it to fetch their numbers again when a run ends.
    private(set) var revision = 0
    /// The series of the open pages (title key to its page), so that a change of the playing item can find its series. At most 12.
    private(set) var remembered: [String: TitleDetailLocal] = [:]
    @ObservationIgnored private var rememberedOrder: [String] = []

    @ObservationIgnored private let preferences: @MainActor () -> FlayerPreferencesStore
    @ObservationIgnored private let cacheParent: () -> URL
    @ObservationIgnored private let library: MediaLibrary?
    /// A local external subtitle selected for the requested playback URL, never the on-screen text.
    @ObservationIgnored private let selectedCaption: (URL) -> URL?
    @ObservationIgnored private var stored: OfflineEpisodeService?
    @ObservationIgnored private var policyLookup: Task<Void, Never>?
    @ObservationIgnored private var itemGeneration: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    init(preferences: @escaping @MainActor () -> FlayerPreferencesStore = { .shared },
         cacheParent: @escaping () -> URL = { FlayerStorageLocations.applicationSupport },
         library: MediaLibrary? = nil,
         selectedCaption: @escaping (URL) -> URL? = { _ in nil }) {
        self.library = library
        self.preferences = preferences
        self.cacheParent = cacheParent
        self.selectedCaption = selectedCaption
    }

    /// Whether the service has been built (tests and fixtures prove they build nothing).
    var hasService: Bool { stored != nil }

    /// Whether the offline folder is already on disk (a summary that must not build the service reads this first).
    var cacheFolderExists: Bool {
        let store = cacheParent().appendingPathComponent(OfflineEpisodeDisk.storeFolder, isDirectory: true)
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: store.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private var isOn: Bool { preferences().value.allowsLocal(.offlinePrefetch) }

    /// The one service. Throws `.disabled` while offline prefetch (or the master switch) is off; the folder is made when it is first built.
    func service() throws -> OfflineEpisodeService {
        guard isOn else { throw OfflineEpisodeError.disabled }
        if let stored { return stored }
        let parent = cacheParent()
        do { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) } catch { throw OfflineEpisodeError.storeUnavailable }
        // The sheet asks for confirmation before removing an inventory entry. Automatic
        // evictions and the public service initializer keep the strict, intact-only policy.
        let made = try OfflineEpisodeService(cacheParent: parent, recoverConfirmedRemovals: true, library: library)
        stored = made
        return made
    }

    // MARK: The server and its grant

    /// The saved server an episode address lies in and the source of its grant. Throws `.unsupported` for an address in no server, and what
    /// the preferences throw (`.permissionRequired`, `.disabled`) when there is no grant.
    func grant(for url: URL) throws -> (server: FlayerWebDAVServer, source: OfflinePersonalFileSource) {
        let prefs = preferences()
        guard prefs.value.allowsLocal(.offlinePrefetch) else { throw OfflineEpisodeError.disabled }
        guard let server = OfflineGrantRules.server(containing: url, in: prefs.value.webDAVServers) else { throw OfflineEpisodeError.unsupported }
        return (server, try prefs.offlineSource(for: server))
    }

    // MARK: Series of the open pages

    /// Registers the page of a series: a later change of the playing item looks for its series here.
    func remember(_ title: TitleDetailLocal) {
        guard title.kind == .series else { return }
        if remembered[title.titleKey] == nil { rememberedOrder.append(title.titleKey) }
        remembered[title.titleKey] = title
        while rememberedOrder.count > 12 { remembered.removeValue(forKey: rememberedOrder.removeFirst()) }
    }

    /// Every media ID of a page's episodes, with the other copies of them.
    static func mediaIDs(of title: TitleDetailLocal) -> Set<Int64> {
        var ids = Set<Int64>()
        for file in title.files + title.seasons.flatMap(\.episodes) + title.relatedSeries.flatMap(\.episodes) {
            ids.insert(file.id)
            for other in file.alternateSources { ids.insert(other.id) }
        }
        return ids
    }

    static func title(_ title: TitleDetailLocal, contains url: URL) -> Bool {
        for file in title.files + title.seasons.flatMap(\.episodes) + title.relatedSeries.flatMap(\.episodes) {
            if TitleDetailQueueBuilder.urlsMatch(file.url, url) { return true }
            if file.alternateSources.contains(where: { TitleDetailQueueBuilder.urlsMatch($0.url, url) }) { return true }
        }
        return false
    }

    /// The playing item changed: a remembered series with a policy starts fetching its next episodes. A local file, an address in no
    /// saved server and a server without a grant do nothing and build nothing.
    func itemChanged(url: URL?) {
        // Even a film without a policy or a grant displaces a waiting automatic run.
        itemGeneration &+= 1
        policyLookup?.cancel()
        guard let url, !remembered.isEmpty, isOn else { return }
        guard let title = remembered.values.first(where: { Self.title($0, contains: url) }) else { return }
        guard let (_, source) = try? grant(for: url), hasService || cacheFolderExists else { return }
        policyLookup = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, let service = try? self.service(),
                  let policy = try? await service.policy(for: title.titleKey, source: source),
                  policy.nextCount > 0, !Task.isCancelled else { return }
            self.retain(title: title, playing: url, automaticGeneration: self.itemGeneration)
        }
    }

    /// Wait for the item-change decision and the run it selected, without a timer or polling.
    func waitForItemChange() async {
        await policyLookup?.value
        await task?.value
    }

    // MARK: Policy and runs

    func policy(for title: TitleDetailLocal, playing url: URL) async throws -> OfflineEpisodePolicy {
        let (_, source) = try grant(for: url)
        guard hasService || cacheFolderExists else { return .init() }
        return try await service().policy(for: title.titleKey, source: source)
    }

    func setPolicy(_ policy: OfflineEpisodePolicy, for title: TitleDetailLocal, playing url: URL) async throws {
        let (_, source) = try grant(for: url)
        try await service().setPolicy(policy, for: title.titleKey, source: source, displayTitle: title.displayTitle)
        revision &+= 1
    }

    /// How many episodes of this series are stored (of this server's grant).
    func storedCount(for title: TitleDetailLocal, playing url: URL) async -> Int {
        guard let (_, source) = try? grant(for: url), hasService || cacheFolderExists,
              let service = try? self.service() else { return 0 }
        let ids = Self.mediaIDs(of: title)
        let stored = await service.storedIdentities(for: source.scope)
        guard let library, ids.contains(where: { $0 < 0 }) else { return stored.filter { ids.contains($0.mediaID) }.count }
        guard let rows = try? library.offlineRows(for: stored) else { return 0 }
        return rows.filter { id, url in ids.contains(id.mediaID) || ids.contains(TitleDetailFile.ephemeralID(for: url)) }.count
    }

    /// Starts fetching the episodes after `url` (the policy's count). A run that is going on is cancelled first. Without a source the call does nothing.
    func retain(title: TitleDetailLocal, playing url: URL) {
        retain(title: title, playing: url, automaticGeneration: nil)
    }

    private func retain(title: TitleDetailLocal, playing url: URL, automaticGeneration: UInt64?) {
        guard let (_, source) = try? grant(for: url), let service = try? self.service() else { return }
        if let old = job, old.isRunning { cancel(old.id, on: service) }
        let previous = task
        previous?.cancel()
        let id = UUID()
        busyTitleKeys.remove(title.titleKey)
        job = Job(id: id, titleKey: title.titleKey)
        // A popover request keeps the selection made at the click, even if playback moves on.
        let manualCaption = automaticGeneration == nil ? selectedCaption(url) : nil
        task = Task { @MainActor [weak self] in
            // Cancelling a run does not synchronously release the service's active slot.
            // Even displaced waiters must drain their predecessor before returning.
            await previous?.value
            guard !Task.isCancelled, self?.job?.id == id,
                  automaticGeneration == nil || automaticGeneration == self?.itemGeneration else {
                self?.ended(jobID: id, titleKey: title.titleKey, failure: nil)
                return
            }
            let selection = automaticGeneration == nil ? manualCaption : self?.selectedCaption(url)
            var captions: [Int64: URL] = [:]
            if let file = selection, file.isFileURL, OfflinePersonalFileSource.captionExtensions.contains(file.pathExtension.lowercased()) {
                for item in title.files + title.seasons.flatMap(\.episodes) + title.relatedSeries.flatMap(\.episodes) {
                    if TitleDetailQueueBuilder.urlsMatch(item.url, url) { captions[item.id] = file; break }
                    if let copy = item.alternateSources.first(where: { TitleDetailQueueBuilder.urlsMatch($0.url, url) }) {
                        captions[copy.id] = file; break
                    }
                }
            }
            let (events, sink) = AsyncStream<OfflineEpisodeEvent>.makeStream()
            let consumer = Task { @MainActor [weak self] in for await event in events { self?.apply(event, jobID: id) } }
            var failure: OfflineEpisodeError?
            do {
                _ = try await service.retainNext(jobID: id, in: title, playing: url, source: source, selectedLocalCaptions: captions,
                                                 onEvent: { sink.yield($0) })
            } catch is CancellationError {
            } catch let error as OfflineEpisodeError {
                failure = error
            } catch {
                failure = .transferFailed
            }
            sink.finish()
            await consumer.value
            self?.ended(jobID: id, titleKey: title.titleKey, failure: failure)
        }
    }

    /// Cancels the run that is going on.
    func stop() {
        guard let running = job, running.isRunning, let service = stored else { return }
        task?.cancel() // also stop a replacement that has not entered the service yet
        cancel(running.id, on: service)
    }

    /// `cancel(jobID:)` is an actor call and the caller is not async, so it is sent along.
    private func cancel(_ id: UUID, on service: OfflineEpisodeService) { Task { await service.cancel(jobID: id) } }

    private func apply(_ event: OfflineEpisodeEvent, jobID: UUID) {
        guard var current = job, current.id == jobID else { return }
        switch event {
        case .started(_, let selected): current.selected = selected
        case .transferring: break
        case .result(_, let outcome):
            current.done += 1
            if case .skipped(_, let error) = outcome { current.skipped.append(error) }
        case .finished: current.isRunning = false
        }
        job = current
        if case .result = event { revision &+= 1 }
    }

    private func ended(jobID: UUID, titleKey: String, failure: OfflineEpisodeError?) {
        guard var current = job, current.id == jobID else { return }
        current.isRunning = false
        if let failure {
            if failure == .busy { busyTitleKeys.insert(titleKey); job = nil; revision &+= 1; return }
            if failure != .cancelled { current.failure = failure }
        }
        job = current
        revision &+= 1
    }

    // MARK: Playing a stored copy

    /// The stored copy of an episode that can play, or nil: offline prefetch is off, the address is in no saved server, the server has no grant,
    /// or nothing playable is stored. Only a server with a grant builds the service.
    func playableCopy(forURL url: URL, mediaID: Int64) async -> Copy? {
        guard let (_, source) = try? grant(for: url), hasService || cacheFolderExists,
              (try? source.check(.init(mediaID: mediaID, url: url), allowingPageID: true)) != nil,
              let id = mediaID > 0 ? mediaID : library?.existingOfflineMediaID(for: url),
              let identity = try? OfflineEpisodeService.identity(.init(mediaID: id, url: url), source: source),
              let service = try? self.service(), await service.canPlay(identity), source.permissionIsCurrent() else { return nil }
        return Copy(service: service, identity: identity)
    }

    /// What the management sheet shows, read from the service in one go.
    struct Snapshot {
        var summary: OfflineEpisodeService.Summary
        var series: [OfflineEpisodeService.PrefetchSeries]
        var inventory: [OfflineEpisodeService.InventoryEntry]
    }

    func snapshot() async throws -> Snapshot {
        let service = try self.service()
        async let summary = service.summary()
        async let series = service.prefetchSeries()
        async let inventory = service.inventory()
        return await Snapshot(summary: summary, series: series, inventory: inventory)
    }
}

private let offlineControllerKey = FlayerSessionSlotKey<OfflineEpisodesController>("library-tools.offline")

extension FlayerSession {
    /// Both detail pages publish their local episodes before any optional artwork or network lookup completes.
    /// Keep the page only for a granted server. Merely opening a page never constructs the service or starts a transfer.
    func rememberOfflineSeries(_ title: TitleDetailLocal) {
        guard title.kind == .series else { return }
        let store = attachedPreferences ?? .shared
        guard store.value.allowsLocal(.offlinePrefetch), let url = title.playbackFile?.url,
              let server = OfflineGrantRules.server(containing: url, in: store.value.webDAVServers),
              store.offlineExportPermission(for: server) == .clearPersonalFileExport else { return }
        offline.remember(title)
    }

    /// The controller; built when first read (it builds no service by itself).
    var offline: OfflineEpisodesController {
        slots.value(for: offlineControllerKey, orInsert: { [weak self] in
            OfflineEpisodesController(preferences: { self?.attachedPreferences ?? .shared }, library: self?.controller.library, selectedCaption: { url in
                guard let player = self?.controller, player.item.stage == .ready,
                      let playing = player.originalSource?.url, TitleDetailQueueBuilder.urlsMatch(playing, url),
                      player.model.media?.sourceURL == playing,
                      let id = player.model.selectedTracks[.subtitle],
                      player.model.tracks.contains(where: { $0.id == id && $0.isExternal }) else { return nil }
                return player.aiSubtitleFile(for: id)
            })
        })
    }

    /// The controller if it has been built; asking does not build it.
    var offlineIfLoaded: OfflineEpisodesController? { slots.value(for: offlineControllerKey) }
}
