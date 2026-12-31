import AppKit
import SwiftUI

/// What the NAS browser needs from the rest of the app; tests replace it.
@MainActor
struct NASBrowserEnvironment {
    var mounter: any NetworkShareMounting
    var playlist: PlaylistStore
    var open: (FlayerOpenRequest) -> Void
    var openItem: (MediaServerItemRef, MediaServerClient) -> Void
    var loadSubtitle: (URL) -> Void
    var makeClient: (MediaServerAccount) -> MediaServerClient
    var probe: (URL) async throws -> MediaServerClient.ServerInfo
    var dismiss: () -> Void
    /// Mounted network & user FUSE volumes; tests pass fakes.
    var mountedVolumes: () -> [URL] = { NetworkShareBrowser.mountedNetworkVolumes() }
    /// The remote drives (QuarkFS, PikPak); tests pass fakes.
    var drives: () -> [any RemoteDriveProvider] = { [] }
    var openApplication: (String) -> Void = { _ in }
    /// One PROPFIND with the given credentials; throws when the server refuses them.
    var verifyWebDAV: (URL, String, String) async throws -> Void = { _, _, _ in }
    var storeWebDAVPassword: (FlayerWebDAVServer, String) throws -> Void = { _, _ in }
    var savedWebDAVServers: () -> [FlayerWebDAVServer] = { [] }
    var savedShares: () -> [FlayerSMBShare] = { [] }
    /// What is mounted where, as the kernel has it.
    var mounts: () -> [NetworkShareBrowser.MountedVolumeInfo] = { [] }
    /// The browser's timers (listing phases, the finished-reading figure). Tests pass an immediate or a manual one.
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// A short notice on the player window (the on-screen display); tests collect them.
    var showNotice: (String) -> Void = { _ in }

    static func live(session: FlayerSession) -> NASBrowserEnvironment {
        NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: session.controller.playlist,
            open: { [weak session] in session?.open($0) },
            openItem: { [weak session] item, client in session?.openMediaServerItem(item, client: client) },
            loadSubtitle: { [weak session] url in
                guard let session, session.filmIsHere else { return }
                session.loadExternal(url, kind: .subtitle)
            },
            makeClient: { MediaServerClient(account: $0, deviceID: FlayerPreferencesStore.shared.mediaServerDeviceID()) },
            probe: { try await MediaServerClient.probe($0) },
            dismiss: { [weak session] in session?.ui.overlay = .none },
            drives: { RemoteDriveRegistry.live.providers },
            openApplication: { bundleID in
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            },
            verifyWebDAV: { try await WebDAVDriveProvider.verify(baseURL: $0, userName: $1, password: $2) },
            storeWebDAVPassword: { server, password in
                try MediaServerKeychainStore(service: FlayerWebDAVServer.keychainService).setToken(password, for: server.keychainAccount)
            },
            savedWebDAVServers: { FlayerPreferencesStore.shared.value.webDAVServers },
            savedShares: { FlayerPreferencesStore.shared.value.smbShares },
            mounts: { NetworkShareBrowser.systemMounts() },
            showNotice: { [weak session] in session?.ui.showOSD($0, symbol: "exclamationmark.triangle") })
    }
}

/// How far the pictures of the folder have been read, for the one line that says so.
@MainActor
final class DrivePictureReading: ObservableObject {
    @Published fileprivate(set) var status = DrivePictureSessionStatus()
}

extension DrivePictureSessionStatus {
    /// The figures that change with every picture put aside; whether anything is being read stays.
    fileprivate var withoutProgress: DrivePictureSessionStatus {
        var status = self
        status.driveReadsFinished = 0
        status.driveReadsTotal = isReading ? 1 : 0
        status.bytesRead = 0
        return status
    }
}

/// Browsing state of the NAS sheet (the @State macro is unavailable under CLT).
@MainActor
final class NASBrowserState: ObservableObject {
    enum Place: Hashable { case volume(URL), share(UUID), server(UUID), drive(String) }
    enum Target: Hashable { case folder(URL), library(String?), remote(RemoteDriveFolder) }
    struct DriveRow: Identifiable, Equatable { let id: String; let title: String; let availability: RemoteDriveAvailability; var isStarting = false }
    struct Crumb: Hashable { let title: String; let target: Target }
    enum Form { case server, share, webdav }
    struct WebDAVDraft: Hashable {
        var name: String; var address: String; var isPikPak: Bool
        /// The offline-prefetch switch of the form starts on (pictures; a new form starts off).
        var allowsOffline = false
    }

    @Published var selection: Place?
    @Published var path: [Crumb] = []
    @Published private(set) var files: [NetworkShareEntry] = [] { didSet { if files != oldValue { filesChanged(from: oldValue) } } }
    @Published private(set) var items: [MediaServerItem] = []
    @Published private(set) var resume: [MediaServerItem] = []
    @Published private(set) var totalItems = 0
    @Published private(set) var loading = false { didSet { if loading != oldValue { loadingChanged() } } }
    @Published var error: String?
    @Published private(set) var volumes: [URL] = []
    @Published private(set) var driveRows: [DriveRow] = []
    /// A drive-specific explanation of the current failure, with an optional button that opens the drive's app.
    @Published private(set) var driveIssue: RemoteDriveIssue?
    @Published private(set) var footnote: String?
    /// "正在启动 QuarkFS…" while a drive starts its helper.
    @Published private(set) var driveNote: String?
    /// Leaving the add-server form (取消, the other form, any sidebar place) cancels its sign-in.
    @Published var form: Form? { didSet { if form != oldValue { cancelSignIn() } } }
    @Published private(set) var webDAVDraft = WebDAVDraft(name: "", address: "", isPikPak: false)
    /// The filter field of the page header (a case- and width-insensitive substring of the file name).
    @Published var filter = "" { didSet { if filter != oldValue, !seeding { pruneSelectionForCurrentFilter() } } }
    /// Whether the compact-width filter field is expanded; owned here so Esc via the window monitor also closes it.
    @Published var isFilterFieldOpen = false
    /// What the folder area shows while a listing runs (spec 2.6).
    @Published private(set) var phase: DriveListingPhase = .idle
    /// A reload failed with a connection error: the last listing stays, dimmed, with a notice.
    @Published private(set) var disconnected = false
    /// Library watch states of the listed files, by library path (summary line).
    @Published private(set) var watchStates: [String: DriveWatchState] = [:]
    /// The session figures of the picture service (footnote, metered notice). The page hears of them only when more has changed than how far
    /// the reading has come: that changes with every picture, and the page would put the whole folder together anew each time.
    let pictureReading = DrivePictureReading()
    private(set) var pictureStatus: DrivePictureSessionStatus {
        get { pictureReading.status }
        set {
            guard newValue != pictureReading.status else { return }
            if newValue.withoutProgress != pictureReading.status.withoutProgress { objectWillChange.send() }
            pictureReading.status = newValue
        }
    }
    /// The finished-reading figure of the footnote is showing (it goes after 6 s).
    @Published private(set) var showsReadingDone = false
    /// The history-off notice was answered (设置 opened, or the page left) for each host.
    @Published private(set) var historyNoticeAnswered: Set<Int> = []
    /// The selected videos of the folder (⌘-click, ⇧-click, ⌘A).
    @Published private(set) var itemSelection = DriveSelection()
    /// The video clicked or keyboard-focused last: the target of 标记为已看 / 未看 (⌘⇧U) while nothing is selected.
    @Published private(set) var focusedID: URL?
    /// True while a tile or row in the active grid/list holds SwiftUI keyboard focus.
    var hasKeyboardItemFocus = false
    /// Bumped when an arrow key starts navigation while no tile/row holds focus yet (after a mouse click or on entering a folder).
    @Published private(set) var focusStartRequest = 0
    /// Armed when a mouse click on a video opened its detail page: a second left mouse-down within the double-click interval closes detail and plays.
    struct ArmedDriveDoubleClick: Equatable {
        var entry: NetworkShareEntry
        var ordered: [NetworkShareEntry]
        var armedAt: Date
    }
    private(set) var armedDoubleClick: ArmedDriveDoubleClick?
    /// Injected clock and interval for armed double-clicks; tests replace them.
    var doubleClickClock: () -> Date = { Date() }
    var doubleClickInterval: () -> TimeInterval = { NSEvent.doubleClickInterval }
    /// How many tiles have a picture that could not be read (the drive sent no data, or the read failed): 重新读取画面 shows while there are some.
    @Published private(set) var failedPictures = 0
    /// Counts the arrangements of a large folder that landed (the page redraws with the new list).
    @Published private(set) var arrangedRevision = 0
    /// Bumped when a drive file plays successfully after a no-data picture state so an open detail page drops its notice and re-reads (tog:S2).
    @Published private(set) var clearedNoDataRevision = 0
    private(set) var clearedNoDataEntryID: URL?
    /// Bumped when online lookup becomes allowed while the browser is mounted so open detail episode rows refresh stills in place (consent:N4).
    @Published private(set) var onlineLookupAllowedRevision = 0
    /// True while a DriveBrowserView is mounted on screen; prevents closed-browser policy updates from firing folder lookups (behaviour:F5).
    private(set) var isBrowserMounted = false
    /// Set when online lookup became allowed while the browser was closed so lookups start as soon as it reappears (behaviour:F5).
    private var needsOnlineRefreshOnAppear = false
    /// Set when `endBrowserSession()` cancelled an in-flight folder lookup so returning with an allowed policy restarts it once.
    private var cancelledLookupNeedsRestart = false
    private var lookupRunID: UInt64 = 0
    /// Recently played drive items mapped from played/entry/stable URL -> (entryID, identity) for clearing no-data on playback start (tog:S2).
    private var recentPlayedIdentities: [URL: (entryID: URL, identity: DriveFileIdentity)] = [:]
    /// What is known of the folders listed in this session, by folder URL (video count, all watched).
    @Published private(set) var folderFacts: [URL: DriveFolderFacts] = [:]
    /// Episode titles of the current folder's series by episode number, when the online lookup gave them.
    @Published private(set) var episodeTitles: [Int: String] = [:]
    /// Opens the detail page of a video (`showDetail`; the session wires it). While it is nil a plain click on a video plays it.
    var openDetail: ((NetworkShareEntry) -> Void)?
    /// The detail page of a video of the folder: a level above its listing (root > folder > ... > detail). Set through `showDetail`.
    @Published var detail: DriveDetailLevel?
    /// Offscreen snapshots only: the settled reading the detail page photographs, instead of the lookups and pictures it would start.
    var snapshotDetailFixture: TitleDetailFixture?
    /// The title of the folder's recognised series, nil when it is not recognised.
    var folderSeriesTitle: String? { folderQuery?.title }
    /// Whether the library records history; marking is disabled while it does not (spec 4).
    var recordsHistory: () -> Bool = { FlayerPreferencesStore.shared.value.persistHistory }
    /// Current picture/lookup policy used by folder and detail online lookups; tests may override to stay isolated from shared preferences.
    var lookupPolicy: () -> DrivePicturePolicy = { DrivePicturePolicy(preferences: FlayerPreferencesStore.shared.value, networkMediaOpen: false) }
    private var lastAppliedPicturePolicy: DrivePicturePolicy?
    /// Called when a watch-marking call is refused by the store (not due to history being off).
    var onMarkRefused: (() -> Void)?
    /// Offscreen snapshots only: the row drawn as hovered.
    private(set) var snapshotHovered: URL?
    /// Offscreen snapshots only: the item drawn as the one with the keyboard.
    var snapshotFocused: URL?
    /// Offscreen snapshots only: the item the folder is scrolled to (a folder of thousands photographed in the middle).
    var snapshotScrollTarget: URL?
    /// The services of the picture, watch and lookup seam; nil in tests that do not need them.
    let services: DriveBrowserServices?
    /// 60 s listing cache for drive series detail page unit discovery (S3).
    var detailUnitDiscoverer = DriveDetailUnitDiscoverer()

    private let environment: NASBrowserEnvironment
    var sleepFunction: (Duration) async throws -> Void { environment.sleep }
    private var phaseTask: Task<Void, Never>?
    private var doneTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    var currentWatchTask: Task<Void, Never>? { watchTask }
    private var preparingDriveTokens: [String: UUID] = [:]
    private var hasFullWatchBatch = false
    private var needsWatchRefreshAfterFullBatch = false
    var detailRefreshTask: Task<Void, Never>?
    var detailRefreshSequence = 0
    private var lookupTask: Task<Void, Never>?
    var currentLookupTask: Task<Void, Never>? { lookupTask }
    /// Keep a row's stable URL separate from its current listing revision and image identity.
    private var listedOffsets: [URL: Int] = [:]
    private var pictureModels: [URL: DriveTilePicture] = [:]
    private var folderPictureModels: [URL: DriveFolderPicture] = [:]
    private var folderArtModels: [URL: DriveFolderArt] = [:]
    /// What the library said of the folders of the last listing that was asked about; a folder that is missing has no answer yet.
    private var folderAnswers: [URL: DriveFolderArt.Answer] = [:]
    /// What stands in the tile of each source; one that is missing has no answer yet.
    @Published private(set) var sourcePictures: [String: SourcePicture] = [:]
    /// The library has other films or posters than when it was asked, or its stills may be shown again or not any more.
    @Published private(set) var artRevision: UInt64 = 0
    /// Offscreen snapshots only: the answers were seeded, nobody is asked.
    private var hasSeededArt = false
    private var snapshotPictures: [URL: (state: DrivePictureState, image: NSImage?)] = [:]
    private var snapshotFolderBackdrops: [URL: NSImage] = [:]
    private var snapshotAwaitedFolders: Set<URL> = []
    /// What the pictures of the listing are decoded at; it follows the width of the grid's tiles.
    private(set) var tilePixelWidth = DriveFrameDecoder.pixelWidth
    private var parsedNames: [URL: ParsedMediaTitle] = [:]
    private var entryLibraryPaths: [URL: String] = [:]
    var entryStableURLs: [URL: URL] = [:]
    private var failedPictureIDs = Set<URL>()
    private(set) var visibleEntryIDs = Set<URL>()
    private var entryOrders: [URL: Int] = [:]
    private var entryOrdersRevision = 0
    private var watchStatesRevision = 0
    private var episodeTitlesRevision = 0
    private var cachedSummary: (filesRevision: Int, arrangedRevision: Int, filter: String, watchRevision: Int, count: Int, value: DriveFolderSummary)?
    private var cachedTitleWidths: (filesRevision: Int, arrangedRevision: Int, entryOrdersRevision: Int, filter: String, episodeTitlesRevision: Int, count: Int, firstID: URL?, lastID: URL?, scaleBucket: Int, language: FlayerL10n.Language, widths: [CGFloat])?
    private var cachedRowTitleReserves: (filesRevision: Int, arrangedRevision: Int, entryOrdersRevision: Int, filter: String, episodeTitlesRevision: Int, count: Int, firstID: URL?, lastID: URL?, widthBucket: Int, columns: Int, scaleBucket: Int, language: FlayerL10n.Language, rows: [Bool])?
    private(set) var titleWidthMeasureCountForTesting = 0
    /// Incremented whenever navigation leaves the current folder so stale async results from an earlier folder are dropped.
    private(set) var navigationGeneration = 0
    /// The folder's recognised series, sent with every picture request of the folder (nil when it is not recognised).
    private var folderQuery: DriveLookupQuery?
    private var lastListing: (key: String, entries: [NetworkShareEntry])?
    private var arranged: (input: DriveArrangeInput, entries: [NetworkShareEntry])?
    private var awaitingFolderBatchReset = false
    private(set) var filesRevision = 0
    /// At most 60 picture requests of this browser are in the picture service's queue at a time (spec 3.2).
    let requestGate = DriveRequestGate()
    private var seeding = false
    private(set) var client: MediaServerClient?
    private var task: Task<Void, Never>?
    private var signIn: Task<Void, Never>?
    /// Decoded posters at tile size, bounded by bytes (least recently used out first). Views read a poster through `poster(for:)`
    /// into their own state, so a poster arriving redraws one tile and never the grid.
    let posterCache = PosterImageCache(byteLimit: NASBrowserState.posterByteLimit)
    private var posterRequests: [String: Task<NSImage?, Never>] = [:]
    nonisolated static let posterByteLimit = 96 * 1024 * 1024
    /// Fetch and decode enough pixels for the widest actual grid tile on a 2× screen.
    nonisolated static let posterPixelWidth = Int(ceil(2 * NASLibraryGrid.maximumTileWidth))
    private(set) var mountedShares: [UUID: URL] = [:]
    private var openedShares = DriveShareFolders()
    /// Where the films of each share are, also of one that is not mounted.
    @Published private(set) var shareRoots: [UUID: URL] = [:]
    private var disconnectingShares = Set<UUID>()

    init(environment: NASBrowserEnvironment, services: DriveBrowserServices? = nil) {
        self.environment = environment
        self.services = services
        if let lookup = services?.lookup as? LiveDriveOnlineLookup { lookup.stillWatches = TitleStillService.driveWatches }
    }

    deinit { task?.cancel(); signIn?.cancel(); phaseTask?.cancel(); doneTask?.cancel(); watchTask?.cancel(); detailRefreshTask?.cancel(); lookupTask?.cancel() }

    /// The history was cleared, or switched off or on: only what is connected now is still known.
    func forgetShareFolders() {
        openedShares.keepOnly(Set(mountedShares.keys))
        shareRoots = shareRoots.filter { mountedShares[$0.key] != nil }
    }

    func refreshVolumes() {
        shareRoots = openedShares.roots(of: environment.savedShares(), connected: Set(mountedShares.keys), mounts: environment.mounts())
        volumes = environment.mountedVolumes()
    }

    /// The footnote shown below the file list: only while a listing is actually displayed, never while
    /// loading or under any error/unavailable state.
    var visibleFootnote: String? {
        guard let note = footnote, !path.isEmpty, !loading, error == nil, driveIssue == nil else { return nil }
        return note
    }

    /// Offscreen snapshots only: puts the browser into a state without a network, a mounted volume or a server.
    func seedForSnapshot(selection: Place?, path: [Crumb] = [], files: [NetworkShareEntry] = [], items: [MediaServerItem] = [],
                         resume: [MediaServerItem] = [], totalItems: Int = 0, posters: [String: NSImage] = [:],
                         driveRows: [DriveRow] = [], startingDrives: Set<String> = [], volumes: [URL] = [], footnote: String? = nil, error: String? = nil,
                         driveIssue: RemoteDriveIssue? = nil, form: Form? = nil, phase: DriveListingPhase = .idle, loading: Bool = false,
                         disconnected: Bool = false, watchStates: [String: DriveWatchState] = [:], pictureStatus: DrivePictureSessionStatus = DrivePictureSessionStatus(),
                         showsReadingDone: Bool? = nil,
                         filter: String = "", driveNote: String? = nil, pictures: [URL: DrivePictureState] = [:], selected: Set<URL> = [],
                         hovered: URL? = nil, folderFacts: [URL: DriveFolderFacts] = [:], episodeTitles: [Int: String] = [:], failedPictures: Int = 0,
                         folderBackdrops: [URL: NSImage] = [:], awaitedFolders: Set<URL> = [], folderFilms: [URL: DriveFolderArt.Answer]? = nil,
                         sourceFilms: [String: SourcePicture]? = nil, webDAVDraft: WebDAVDraft? = nil) {
        seeding = true; defer { seeding = false }
        if let webDAVDraft { self.webDAVDraft = webDAVDraft }
        self.snapshotHovered = hovered
        self.folderFacts = folderFacts; self.episodeTitles = episodeTitles; self.episodeTitlesRevision &+= 1; self.invalidateTitleWidthCaches(); self.failedPictures = failedPictures
        self.snapshotFolderBackdrops = folderBackdrops; self.snapshotAwaitedFolders = awaitedFolders
        folderPictureModels.values.forEach { $0.disappear() }; folderPictureModels = [:]
        folderArtModels.values.forEach { $0.disappear() }; folderArtModels = [:]
        hasSeededArt = folderFilms != nil || sourceFilms != nil
        folderAnswers = hasSeededArt ? Dictionary(files.map { ($0.url, folderFilms?[$0.url] ?? .init()) }, uniquingKeysWith: { first, _ in first }) : [:]
        sourcePictures = sourceFilms ?? [:]
        snapshotPictures = pictures.mapValues { state in
            if case .picture(let picture) = state { return (state, DriveFrameDecoder.snapshotImage(picture)) }
            return (state, nil)
        }
        self.filter = filter; self.isFilterFieldOpen = false; self.disconnected = disconnected; self.watchStates = watchStates; self.pictureStatus = pictureStatus
        self.doneTask?.cancel(); self.doneTask = nil
        self.awaitingFolderBatchReset = false
        (services?.pictures as? FakeDrivePictureService)?.setStatus(pictureStatus)
        watchStatesRevision &+= 1; cachedSummary = nil; entryLibraryPaths = [:]; entryStableURLs = [:]
        hasFullWatchBatch = !files.isEmpty && !loading; needsWatchRefreshAfterFullBatch = false
        detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
        self.driveNote = driveNote
        self.loading = loading; self.phase = phase
        self.selection = selection; self.path = path; self.files = files; self.items = items; self.resume = resume
        // merge:F2: compute slow-pause / showsReadingDone after selection & path are assigned so currentFolderRef matches this seed.
        let slowPausedHere = pictureStatus.isPausedForSlowDrive(currentFolderRef?.source.driveID)
        self.showsReadingDone = showsReadingDone ?? (!pictureStatus.isReading && !slowPausedHere && !pictureStatus.readFailures.isEmpty)
        self.totalItems = totalItems
        preparingDriveTokens = [:]
        for id in startingDrives { preparingDriveTokens[id] = UUID() }
        self.driveRows = driveRows.map { row in
            var row = row
            if startingDrives.contains(row.id) { row.isStarting = true }
            else if row.isStarting { preparingDriveTokens[row.id] = UUID() }
            return row
        }
        self.volumes = volumes
        self.footnote = footnote; self.error = error; self.driveIssue = driveIssue; self.form = form
        var selection = DriveSelection()
        for id in selected { selection.toggle(id) }
        self.itemSelection = selection
        for (id, image) in posters {
            posterCache.insert(image, cost: Int(image.size.width * image.size.height * 4), for: Self.posterKey(id))
        }
    }

    private static func posterKey(_ itemID: String) -> PosterImageKey {
        PosterImageKey(path: "mediaserver/\(itemID)", pixelWidth: posterPixelWidth)
    }

    // MARK: Remote drives

    func refreshDrives() {
        driveRows = environment.drives().map {
            DriveRow(id: $0.id, title: $0.displayName, availability: $0.availability, isStarting: preparingDriveTokens[$0.id] != nil)
        }
        .filter { $0.availability != .hidden }
        // The drive that is open was removed (a server removed in settings while the sheet is open).
        if case .drive(let id)? = selection, !driveRows.contains(where: { $0.id == id }) { begin(nil) }
    }

    private func syncStartingDriveRows() {
        for index in driveRows.indices {
            let starting = preparingDriveTokens[driveRows[index].id] != nil
            if driveRows[index].isStarting != starting { driveRows[index].isStarting = starting }
        }
    }

    private func drive(_ id: String) -> (any RemoteDriveProvider)? { environment.drives().first { $0.id == id } }

    func selectDrive(_ id: String) {
        guard let provider = drive(id) else { return }
        openDriveRoot(provider)
    }

    private func openDriveRoot(_ provider: any RemoteDriveProvider, root current: RemoteDriveFolder? = nil) {
        begin(.drive(provider.id))
        switch provider.availability {
        case .hidden: break
        case .needsAttention(let issue): driveIssue = issue
        case .ready:
            footnote = provider.footnote
            let root = current ?? provider.rootFolder
            path = [Crumb(title: provider.displayName, target: .remote(root))]
            loadRemote(provider, root)
        }
    }

    // MARK: WebDAV servers

    static let pikPakDraft = WebDAVDraft(name: "PikPak", address: FlayerWebDAVServer.pikPakAddress, isPikPak: true)

    /// Tells the person something short on the player window (a failed side step that must not undo what succeeded).
    func notify(_ text: String) { environment.showNotice(text) }

    /// The add-server form, empty or prefilled for PikPak.
    func openWebDAVForm(pikPak: Bool = false) {
        begin(nil)
        webDAVDraft = pikPak ? Self.pikPakDraft : WebDAVDraft(name: "", address: "", isPikPak: false)
        form = .webdav
    }

    /// Validates the address, verifies the credentials with one PROPFIND, then stores the password in the
    /// Keychain and `save`s the server, which then opens. Nothing is kept unless the server accepts them.
    func submitWebDAV(name: String, address: String, userName: String, password: String,
                      save: @escaping (FlayerWebDAVServer) -> Void) {
        signIn?.cancel(); error = nil
        let url: URL
        do { url = try FlayerWebDAVServer.validatedBaseURL(address) } catch { self.error = Self.message(error); return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.contains(":"), user.isEmpty == password.isEmpty else {
            error = user.isEmpty ? FL("只填写了密码：匿名服务器请把用户名和密码都留空") : FL("请填写密码"); return
        }
        guard !environment.savedWebDAVServers().contains(where: { FlayerWebDAVServer.addressKey($0.baseURL) == FlayerWebDAVServer.addressKey(url) }) else {
            error = FL("已经添加过这个服务器"); return
        }
        let server = FlayerWebDAVServer(name: title.isEmpty ? (url.host ?? "WebDAV") : title, baseURL: url, userName: user)
        loading = true
        signIn = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.loading = false } }
            do {
                try await self.environment.verifyWebDAV(url, user, password)
                try Task.checkCancellation()
                if !user.isEmpty {
                    do { try self.environment.storeWebDAVPassword(server, password) }
                    catch { throw FlayerError(category: .permissionDenied, message: FL("无法把登录凭据保存到钥匙串")) }
                }
                self.signIn = nil
                save(server)
                self.refreshDrives()
                self.selectDrive(server.driveID)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.signIn = nil; self.error = Self.message(error) }
            }
        }
    }

    /// 重试: lists the folder again, or checks the drive's state again when no folder is open.
    func retry() {
        guard case .drive(let id)? = selection else { reload(); return }
        if id == "quarkfs", let provider = drive(id) {
            // Explicit retry may follow a port change. Never make a request to a breadcrumb's
            // old listener. Trust only the provider's current local root and normal per-request checks.
            (provider as? WebDAVDriveProvider)?.resetForExplicitBrowserRetry?()
            let root = provider.rootFolder, fresh = root.url
            guard fresh.scheme == "http", fresh.host == "127.0.0.1", fresh.port != nil,
                  fresh.user == nil, fresh.password == nil, fresh.query == nil, fresh.fragment == nil,
                  fresh.path.isEmpty || fresh.path == "/" else {
                begin(.drive(id)); error = Self.message(WebDAVClient.outside()); return
            }
            if path.isEmpty { openDriveRoot(provider, root: root); return }
            if case .remote(let old)? = path.first?.target, old.url != fresh {
                openDriveRoot(provider, root: root); return
            }
        }
        if path.isEmpty { selectDrive(id) } else { reload() }
    }

    /// The provider's own fix for the current failure (a re-login, say), then the folder is listed again.
    func runDriveIssueAction() {
        guard case .drive(let id)? = selection, let provider = drive(id), let action = driveIssue?.action else { return }
        task?.cancel()
        loading = true; error = nil
        task = Task { [weak self] in
            do { try await provider.performIssueAction(action.id) }
            catch is CancellationError { return }
            catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false; self.error = Self.message(error); return
            }
            guard let self, !Task.isCancelled else { return }
            self.retry()
        }
    }

    func openDriveApplication() {
        if let id = driveIssue?.openApplicationBundleID { environment.openApplication(id) }
    }

    private func loadRemote(_ provider: any RemoteDriveProvider, _ folder: RemoteDriveFolder) {
        task?.cancel()
        let key = folder.url.absoluteString
        let keeps = lastListing?.key == key
        loading = true; error = nil; driveIssue = nil
        if !keeps {
            navigationGeneration &+= 1
            resetPictureBatchForNavigation()
            lastListing = nil; arranged = nil; entryOrders = [:]; disconnected = false
            watchTask?.cancel(); watchTask = nil; hasFullWatchBatch = false; needsWatchRefreshAfterFullBatch = false
            detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
            cancelLookup()
            files = []
            if !watchStates.isEmpty { watchStates = [:]; watchStatesRevision &+= 1; cachedSummary = nil }
        }
        let generation = navigationGeneration
        let preparingToken: UUID?
        if let note = provider.preparingNote {
            let token = UUID()
            preparingToken = token
            preparingDriveTokens[provider.id] = token
            syncStartingDriveRows()
            driveNote = note
        } else {
            preparingToken = nil
            if preparingDriveTokens.removeValue(forKey: provider.id) != nil { syncStartingDriveRows() }
            driveNote = nil
        }
        task = Task { [weak self] in
            defer {
                if let self, let token = preparingToken, self.preparingDriveTokens[provider.id] == token {
                    self.preparingDriveTokens.removeValue(forKey: provider.id)
                    self.syncStartingDriveRows()
                }
            }
            do {
                let entries = try await provider.list(folder)
                guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
                self.files = entries; self.loading = false; self.driveNote = nil; self.disconnected = false
                self.lastListing = (key, entries)
                self.footnote = provider.footnote
                self.folderListed()
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
                self.loading = false; self.driveNote = nil
                if keeps, DriveFolderNotices.isConnectionLoss(error) { self.disconnected = true; return }
                self.footnote = nil
                self.driveIssue = (error as? FlayerError).flatMap { provider.issue(for: $0) }
                self.error = self.driveIssue?.message ?? Self.message(error)
            }
        }
    }

    /// The listed siblings (or the given queue) become the queue (each through the provider) and the chosen file opens.
    private func playRemote(_ entry: NetworkShareEntry, provider: any RemoteDriveProvider, queue siblings: [NetworkShareEntry], fromStart: Bool) {
        guard PlaylistStore.isPlaylistFile(entry.url) == false else { return }
        task?.cancel()
        loading = true; error = nil
        let place = selection, folder = currentFolderRef, revision = filesRevision
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let chosen = try await provider.playbackSource(for: entry)
                var queue: [MediaSource] = []
                for sibling in siblings {
                    try Task.checkCancellation()
                    queue.append(sibling.url == entry.url ? chosen : try await provider.playbackSource(for: sibling))
                }
                guard let self, !Task.isCancelled, self.selection == place else { return }
                guard self.currentFolderRef == folder else { self.loading = false; return }
                // Resolution can suspend. Recheck before changing the playlist or opening media.
                if self.filesRevision != revision {
                    guard let rows = self.playbackRows(for: entry, queue: siblings) else { self.loading = false; return }
                    let retained = Set(rows)
                    queue = zip(siblings, queue).compactMap { retained.contains($0.0) ? $0.1 : nil }
                }
                if !queue.isEmpty {
                    self.environment.playlist.load(sources: queue)
                    if let index = queue.firstIndex(where: { $0.url == chosen.url }) { self.environment.playlist.setCurrent(queue[index]) }
                }
                self.loading = false
                self.rememberPlaybackIdentity(for: entry, playedURL: chosen.url)
                // Pause running drive picture reads before playback opens so they stop competing with playback start.
                self.services?.pictures.apply(DrivePicturePolicy(preferences: FlayerPreferencesStore.shared.value, networkMediaOpen: true))
                self.environment.open(.init(source: .url(chosen.url), startTime: fromStart ? 0 : nil))
                self.environment.dismiss()
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false; self.error = Self.message(error)
            }
        }
    }

    private func loadRemoteSubtitle(_ entry: NetworkShareEntry, provider: any RemoteDriveProvider) {
        let place = selection
        task?.cancel()
        task = Task { [weak self] in
            do {
                let file = try await provider.downloadSubtitle(entry)
                guard let self, !Task.isCancelled, self.selection == place else { return }
                self.environment.loadSubtitle(file)
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.error = Self.message(error)
            }
        }
    }

    // MARK: SMB and mounted volumes

    func selectVolume(_ volume: URL) {
        begin(.volume(volume))
        path = [Crumb(title: volume.lastPathComponent, target: .folder(volume))]
        loadFolder(volume)
    }

    /// Mounts (or reuses the mount of) a saved share, then lists the folder it names.
    func connect(_ share: FlayerSMBShare) {
        guard !disconnectingShares.contains(share.id) else { return }
        let previous = mountedShares[share.id]
        begin(.share(share.id))
        loading = true
        let mounter = environment.mounter
        task = Task { [weak self] in
            do {
                let mount: URL
                if let previous { mount = previous } else { mount = try await mounter.mount(share.url, guest: share.guest) }
                guard let self, !Task.isCancelled else {
                    if previous == nil { try? await mounter.unmount(mount) }
                    return
                }
                self.mountedShares[share.id] = mount
                var folder = mount
                for component in share.url.pathComponents.filter({ $0 != "/" }).dropFirst() { folder.appendPathComponent(component, isDirectory: true) }
                if folder != mount {
                    let candidate = folder
                    let exists = await Task.detached(priority: .userInitiated) { FileManager.default.fileExists(atPath: candidate.path) }.value
                    guard !Task.isCancelled else { return }
                    if !exists { folder = mount }
                }
                self.openedShares.opened(share, at: folder, mount: mount, among: self.environment.savedShares())
                self.path = [Crumb(title: share.name, target: .folder(folder))]
                self.loadFolder(folder)
                self.refreshVolumes()
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false
                self.error = Self.message(error)
            }
        }
    }

    func disconnect(_ share: FlayerSMBShare) {
        guard let mount = mountedShares[share.id], disconnectingShares.insert(share.id).inserted else { return }
        if selection == .share(share.id) { begin(nil) }
        let mounter = environment.mounter
        Task { [weak self] in
            defer { self?.disconnectingShares.remove(share.id) }
            do { try await mounter.unmount(mount); self?.mountedShares.removeValue(forKey: share.id) }
            catch { self?.error = Self.message(error) }
            self?.refreshVolumes()
        }
    }

    func activate(_ entry: NetworkShareEntry) {
        guard isCurrentActionEntry(entry) else { return }
        if case .drive(let id)? = selection {
            guard let provider = drive(id) else { begin(nil); return }
            switch entry.kind {
            case .folder:
                filter = ""; isFilterFieldOpen = false
                let folder = RemoteDriveFolder(url: entry.url, itemID: entry.itemID)
                path.append(Crumb(title: entry.name, target: .remote(folder)))
                loadRemote(provider, folder)
            case .media: playQueue(entry, queue: nil, fromStart: false)
            case .subtitle: loadRemoteSubtitle(entry, provider: provider)
            }
            return
        }
        // Rows of a share or volume are file URLs; anything else is a stale row of a drive that is gone.
        guard entry.url.isFileURL else { return }
        switch entry.kind {
        case .folder:
            filter = ""; isFilterFieldOpen = false
            path.append(Crumb(title: entry.name, target: .folder(entry.url)))
            loadFolder(entry.url)
        case .media: play(entry)
        case .subtitle: environment.loadSubtitle(entry.url)
        }
    }

    /// The listed siblings become the queue and the chosen file opens as itself, so
    /// the coordinator does not rescan the share folder on the main actor. A playlist
    /// file opens as it does from Finder: parsed into the queue (a .cue sheet stays media).
    func play(_ entry: NetworkShareEntry, queue given: [NetworkShareEntry]? = nil, fromStart: Bool = false) {
        guard let rows = playbackRows(for: entry, queue: given) else { return }
        playLocal(entry, queue: rows, fromStart: fromStart)
    }

    private func playLocal(_ entry: NetworkShareEntry, queue: [NetworkShareEntry], fromStart: Bool) {
        if PlaylistStore.isPlaylistFile(entry.url) {
            environment.open(FlayerExternalOpenService.request(forLocal: [entry.url]))
        } else {
            rememberPlaybackIdentity(for: entry, playedURL: entry.url)
            let siblings = queue.map { MediaSource(url: $0.url) }
            if !siblings.isEmpty {
                environment.playlist.load(sources: siblings)
                if let index = siblings.firstIndex(where: { $0.url == entry.url }) {
                    environment.playlist.setCurrent(siblings[index])
                }
            }
            environment.open(.init(source: .url(entry.url), startTime: fromStart ? 0 : nil))
        }
        environment.dismiss()
    }

    /// Plays `entry` with `queue` (default: the listed siblings) as the queue, from the saved position or from the start.
    func playQueue(_ entry: NetworkShareEntry, queue: [NetworkShareEntry]?, fromStart: Bool) {
        guard let rows = playbackRows(for: entry, queue: queue) else { return }
        playValidatedQueue(entry, queue: rows, fromStart: fromStart)
    }

    private func playValidatedQueue(_ entry: NetworkShareEntry, queue: [NetworkShareEntry], fromStart: Bool) {
        if case .drive(let id)? = selection {
            guard let provider = drive(id) else { begin(nil); return }
            playRemote(entry, provider: provider, queue: queue, fromStart: fromStart)
        } else {
            guard entry.url.isFileURL else { return }
            playLocal(entry, queue: queue, fromStart: fromStart)
        }
    }

    private func loadFolder(_ folder: URL) {
        task?.cancel()
        let key = folder.absoluteString
        let keeps = lastListing?.key == key
        loading = true; error = nil
        if !keeps {
            navigationGeneration &+= 1
            resetPictureBatchForNavigation()
            lastListing = nil; arranged = nil; entryOrders = [:]; disconnected = false
            watchTask?.cancel(); watchTask = nil; hasFullWatchBatch = false; needsWatchRefreshAfterFullBatch = false
            detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
            cancelLookup()
            files = []
            if !watchStates.isEmpty { watchStates = [:]; watchStatesRevision &+= 1; cachedSummary = nil }
        }
        let generation = navigationGeneration
        let volumeKey: String
        switch selection {
        case .share(let id): volumeKey = mountedShares[id]?.standardizedFileURL.path ?? id.uuidString
        case .volume(let mount): volumeKey = mount.standardizedFileURL.path
        default: volumeKey = "volume"
        }
        task = Task { [weak self] in
            do {
                let entries = try await NetworkShareBrowser.list(folder, volumeKey: volumeKey)
                guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
                self.files = entries; self.loading = false; self.disconnected = false
                self.lastListing = (key, entries)
                self.folderListed()
            } catch {
                guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
                self.loading = false
                if keeps, DriveFolderNotices.isConnectionLoss(error) { self.disconnected = true; return }
                self.error = Self.message(error)
            }
        }
    }

    // MARK: Jellyfin / Emby

    func selectServer(_ account: MediaServerAccount) {
        let previous = selection == .server(account.id) ? client : nil
        begin(.server(account.id))
        let current = environment.makeClient(account)
        client = current
        if previous !== current { TitleStillService.serverAvailable(current, in: self) }
        path = [Crumb(title: account.name, target: .library(nil))]
        loadLibrary(nil)
    }

    func activate(_ item: MediaServerItem) {
        guard let client else { return }
        if item.isFolder {
            path.append(Crumb(title: item.name, target: .library(item.id)))
            loadLibrary(item.id)
        } else {
            environment.openItem(MediaServerItemRef(item), client)
            environment.dismiss()
        }
    }

    func loadMore() {
        guard let client, case .library(let parent?)? = path.last?.target, items.count < totalItems, !loading else { return }
        let start = items.count
        loading = true
        task = Task { [weak self] in
            do {
                let page = try await client.items(parentID: parent, start: start)
                guard let self, !Task.isCancelled else { return }
                self.items += page.items; self.totalItems = page.totalRecordCount; self.loading = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false; self.error = Self.message(error)
            }
        }
    }

    private func loadLibrary(_ parent: String?) {
        guard let client else { return }
        task?.cancel()
        loading = true; error = nil; items = []; resume = []; totalItems = 0
        task = Task { [weak self] in
            do {
                var resume: [MediaServerItem] = []
                let page: MediaServerItemsPage
                if let parent { page = try await client.items(parentID: parent) }
                else {
                    let views = try await client.views()
                    page = MediaServerItemsPage(items: views, totalRecordCount: views.count, startIndex: 0)
                    resume = (try? await client.resumeItems()) ?? []
                }
                guard let self, !Task.isCancelled else { return }
                self.items = page.items; self.totalItems = page.totalRecordCount; self.resume = resume
                self.loading = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false; self.error = Self.message(error)
            }
        }
    }

    /// The poster of an item at tile size: from the cache, else fetched and decoded off the main actor (one request per item at a
    /// time, shared between callers). Nil when the item has none or the request failed (it is asked again when the card returns).
    func poster(for item: MediaServerItem) async -> NSImage? {
        let key = Self.posterKey(item.id)
        if let hit = posterCache.image(for: key) { return hit }
        if let running = posterRequests[item.id] { return await running.value }
        guard let client, let tag = item.primaryImageTag else { return nil }
        let request = Task { [weak self] () -> NSImage? in
            let data = try? await client.image(itemID: item.id, tag: tag, width: Self.posterPixelWidth)
            guard let data else { return nil }
            let decoded = await Task.detached(priority: .utility) { PosterDecoder.decode(data: data, pixelWidth: NASBrowserState.posterPixelWidth) }.value
            guard let decoded, let self else { return nil }
            let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
            // Another place was chosen meanwhile: the picture belongs to the old one.
            if self.client === client { self.posterCache.insert(image, cost: decoded.cost, for: key) }
            return image
        }
        posterRequests[item.id] = request
        let image = await request.value
        posterRequests[item.id] = nil
        return self.client === client ? image : nil
    }

    // MARK: Adding sources

    /// Finds the server, signs in (the token goes to the Keychain only) and returns the account to save.
    func addServer(address: String, userName: String, password: String) async -> MediaServerAccount? {
        error = nil; loading = true
        // A cancelled sign-in leaves the flags to whatever replaced it.
        defer { if !Task.isCancelled { loading = false } }
        do {
            let base = try MediaServerAccount.validatedBaseURL(address)
            let info = try await environment.probe(base)
            let pending = MediaServerAccount(kind: info.kind, name: info.name, baseURL: info.baseURL, userName: userName, serverID: info.serverID)
            return try await environment.makeClient(pending).authenticate(userName: userName, password: password)
        } catch is CancellationError {
            return nil
        } catch {
            if !Task.isCancelled { self.error = Self.message(error) }
            return nil
        }
    }

    /// Signs in on a task that leaving the form cancels; `save` stores the account, which then
    /// opens. A sign-in cancelled after the server issued its token gives that token up again,
    /// unless `isSaved` says a saved account already uses it.
    func submitServer(address: String, userName: String, password: String,
                      isSaved: @escaping (MediaServerAccount) -> Bool, save: @escaping (MediaServerAccount) -> Void) {
        signIn?.cancel()
        signIn = Task { [weak self] in
            guard let self else { return }
            let account = await self.addServer(address: address, userName: userName, password: password)
            guard !Task.isCancelled else {
                if let account, !isSaved(account) {
                    let client = self.environment.makeClient(account)
                    Task { try? await client.logout() }
                }
                return
            }
            self.signIn = nil
            guard let account else { return }
            save(account)
            self.selectServer(account)
        }
    }

    func cancelSignIn() {
        guard let signIn else { return }
        signIn.cancel(); self.signIn = nil
        loading = false
    }

    func makeShare(address: String, name: String, guest: Bool) -> FlayerSMBShare? {
        do {
            let url = try NetworkShareURL.validate(address)
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = NetworkShareURL.shareName(url) ?? url.host ?? "SMB"
            error = nil
            return FlayerSMBShare(name: title.isEmpty ? fallback : title, url: url, guest: guest)
        } catch {
            self.error = Self.message(error)
            return nil
        }
    }

    // MARK: Levels of the page (spec 1.1: root -> source -> folder ...)

    /// The root level: the sources, no form open.
    var isRoot: Bool { selection == nil && form == nil }

    /// The title of the level shown: the open folder, else the source (a source that cannot list has no folder), else the form.
    var levelTitle: String {
        if let form { return Self.formTitle(form, draft: webDAVDraft) }
        if let last = path.last { return last.title }
        switch selection {
        case .drive(let id)?: return driveRows.first { $0.id == id }?.title ?? ""
        default: return ""
        }
    }

    /// Titles of the levels below the root, as the breadcrumb lists them (a source that cannot list still names itself).
    var levelTitles: [String] {
        if form != nil { return [] }
        if !path.isEmpty { return path.map(\.title) }
        if case .drive(let id)? = selection, let row = driveRows.first(where: { $0.id == id }) { return [row.title] }
        return []
    }

    static func formTitle(_ form: Form, draft: WebDAVDraft) -> String {
        switch form {
        case .server: return FL("添加 Jellyfin / Emby 服务器")
        case .share: return FL("添加 SMB 共享")
        case .webdav: return draft.isPikPak ? "PikPak" : FL("添加 WebDAV 服务器")
        }
    }

    /// The title of the level one step up (the back button's label): the parent folder, else the root.
    var parentTitle: String {
        let titles = levelTitles
        if form == nil, titles.count >= 2 { return titles[titles.count - 2] }
        return FL("NAS 与媒体库")
    }

    /// Escape closes an open drive detail page, else clears the filter (and compact filter bar), else clears the selection,
    /// else lets the host close the overlay or forward to the window.
    @discardableResult
    func handleEscape(host: DriveBrowserHost = .overlay) -> Bool {
        if detail != nil {
            closeDetail()
            return true
        }
        switch DriveKeyboard.effect(of: .escape, focused: nil, filter: filter, hasSelection: !itemSelection.isEmpty, host: host) {
        case .clearFilter:
            filter = ""
            isFilterFieldOpen = false
            return true
        case .clearSelection:
            clearSelection()
            return true
        case .closeOverlay, .nothing, .openFocused, .playFocused, .goUp, .focusFilter:
            if isFilterFieldOpen {
                isFilterFieldOpen = false
                return true
            }
            return false
        }
    }

    func setFocusedID(_ id: URL?) {
        if focusedID != id { focusedID = id }
    }

    func requestInitialItemFocus() {
        focusStartRequest &+= 1
    }

    func disarmDoubleClick() { armedDoubleClick = nil }

    /// Consumes the second left mouse-down of a double-click that opened the detail level: closes detail and returns the entry to play.
    func takeDoubleClickPlay(clickCount: Int) -> (entry: NetworkShareEntry, ordered: [NetworkShareEntry])? {
        guard let armed = armedDoubleClick else { return nil }
        armedDoubleClick = nil
        guard clickCount >= 2,
              detail?.entry == armed.entry,
              doubleClickClock().timeIntervalSince(armed.armedAt) <= doubleClickInterval() else { return nil }
        closeDetail()
        return (armed.entry, armed.ordered)
    }

    /// Back to the sources.
    func goRoot() { begin(nil) }

    /// One level up: the parent folder, or the root from a source's first level and from a form. Cancels a running listing.
    func goUp() {
        armedDoubleClick = nil
        if detail != nil { detail = nil; return }
        if form != nil || path.count <= 1 { goRoot() } else { navigate(to: path.count - 2) }
    }

    /// The folder being listed, as the seam names it (nil for Jellyfin / Emby and for the root).
    var currentFolderRef: DriveFolderRef? {
        guard let crumb = path.last else { return nil }
        return folderRef(for: crumb)
    }

    /// Converts a breadcrumb of the current drive/share/volume into its seam `DriveFolderRef` (S3).
    func folderRef(for crumb: Crumb) -> DriveFolderRef? {
        switch (crumb.target, selection) {
        case (.remote(let folder), .drive(let id)?): return DriveFolderRef(source: .remote(driveID: id), url: folder.url, itemID: folder.itemID)
        case (.folder(let url), .share(let id)?): return DriveFolderRef(source: .share(id), url: url)
        case (.folder(let url), .volume(let mount)?): return DriveFolderRef(source: .volume(mount), url: url)
        default: return nil
        }
    }

    /// The stable URL of a listed media entry, cached per folder listing revision.
    func stableURL(of entry: NetworkShareEntry) -> URL? {
        guard entry.kind == .media else { return nil }
        if let cached = entryStableURLs[entry.id] { return cached }
        guard let services, let folder = currentFolderRef,
              let stable = services.listing.stableSource(for: entry, in: folder) else { return nil }
        entryStableURLs[entry.id] = stable.url
        if entryLibraryPaths[entry.id] == nil {
            entryLibraryPaths[entry.id] = DriveFileIdentity.libraryPath(for: stable)
        }
        return stable.url
    }

    /// The library path of a listed file, cached per folder listing revision.
    func libraryPath(of entry: NetworkShareEntry) -> String? {
        guard entry.kind == .media else { return nil }
        if let cached = entryLibraryPaths[entry.id] { return cached }
        guard let services, let folder = currentFolderRef,
              let stable = services.listing.stableSource(for: entry, in: folder) else { return nil }
        entryStableURLs[entry.id] = stable.url
        let path = DriveFileIdentity.libraryPath(for: stable)
        entryLibraryPaths[entry.id] = path
        return path
    }

    /// What the arranged list of the page is made from now (the folder's listing, the sort, the filter, the subtitle switch).
    func arrangementInput(sort: DriveBrowserSort, showsSubtitles: Bool) -> DriveArrangeInput {
        DriveArrangeInput(filesRevision: filesRevision, sort: sort, filter: filter, showsSubtitles: showsSubtitles, parentNames: parentNames)
    }

    /// The listed entries as the page shows them: ordered, filtered, subtitles only when asked for. Up to 500 entries this is computed here; a
    /// larger folder is arranged on a background task (`arrange`) and this returns the last arrangement of the same folder until it lands, never
    /// showing entries from an earlier folder or sorting 5000 names on the main actor. Offscreen pictures are photographed settled, so they arrange in place.
    func visibleEntries(sort: DriveBrowserSort, showsSubtitles: Bool) -> [NetworkShareEntry] {
        let input = arrangementInput(sort: sort, showsSubtitles: showsSubtitles)
        if let arranged, arranged.input == input { return arranged.entries }
        if !DriveEntryArranger.isLarge(files.count) || FlayerSnapshotMode.isActive || seeding {
            let entries = DriveBrowserOrdering.visible(files, sort: sort, filter: filter, showsSubtitles: showsSubtitles, parents: parentNames)
            arranged = (input, entries)
            rebuildEntryOrders(entries)
            return entries
        }
        // filesChanged either remaps a compatible order to this listing or discards it.
        return arranged?.entries ?? []
    }

    /// The display order index of `entry` in the current arranged list (O(1), avoiding per-body `enumerated()` allocations).
    func order(of entry: NetworkShareEntry) -> Int { entryOrders[entry.id] ?? 0 }

    private func rebuildEntryOrders(_ entries: [NetworkShareEntry]) {
        var orders: [URL: Int] = Dictionary(minimumCapacity: entries.count)
        for (index, entry) in entries.enumerated() { orders[entry.id] = index }
        entryOrders = orders
        entryOrdersRevision &+= 1
    }

    /// A large folder whose arrangement for these inputs has not landed yet: the page shows a spinner, not an empty folder.
    func isArranging(sort: DriveBrowserSort, showsSubtitles: Bool) -> Bool {
        DriveEntryArranger.isLarge(files.count) && arranged?.input != arrangementInput(sort: sort, showsSubtitles: showsSubtitles)
    }

    /// Arranges the folder off the main actor (the page runs it whenever the listing, the sort, the filter or the subtitle switch changes). A
    /// newer request replaces an older one; the result is dropped when the inputs moved on meanwhile.
    func arrange(sort: DriveBrowserSort, showsSubtitles: Bool) async {
        let input = arrangementInput(sort: sort, showsSubtitles: showsSubtitles)
        if arranged?.input == input { return }
        let entries = await DriveEntryArranger.arrange(files, sort: sort, filter: filter, showsSubtitles: showsSubtitles, parents: input.parentNames)
        guard !Task.isCancelled, arrangementInput(sort: sort, showsSubtitles: showsSubtitles) == input else { return }
        arranged = (input, entries)
        rebuildEntryOrders(entries)
        arrangedRevision &+= 1
        cachedSummary = nil
    }

    /// The entries as the page shows them with the saved sort and subtitle switch (what the menu items act on).
    func preferredVisibleEntries() -> [NetworkShareEntry] {
        let preferences = FlayerPreferencesStore.shared.value
        return visibleEntries(sort: preferences.driveBrowserSort, showsSubtitles: preferences.driveBrowserShowsSubtitles)
    }

    func summary(of entries: [NetworkShareEntry]) -> DriveFolderSummary {
        if let cached = cachedSummary,
           cached.filesRevision == filesRevision,
           cached.arrangedRevision == arrangedRevision,
           cached.filter == filter,
           cached.watchRevision == watchStatesRevision,
           cached.count == entries.count {
            return cached.value
        }
        let value = DriveFolderSummary.make(entries: entries) { [self] entry in
            libraryPath(of: entry).flatMap { watchStates[$0] }?.phase
        }
        cachedSummary = (filesRevision, arrangedRevision, filter, watchStatesRevision, entries.count, value)
        return value
    }

    private func invalidateTitleWidthCaches() {
        cachedTitleWidths = nil
        cachedRowTitleReserves = nil
    }

    /// Decides per grid row (chunked by `columns`) whether any tile title in that row needs two lines at the real
    /// `tileTitleWidth`, caching single-line title widths separately from `(widthBucket, columns)` so live window
    /// resizing never re-measures text per frame (look:F1, t25-fix2:S2).
    func rowReservesSecondTitleLine(for entries: [NetworkShareEntry], columns: Int, tileTitleWidth: CGFloat, textScale: CGFloat) -> [Bool] {
        guard !entries.isEmpty else { return [] }
        let cols = max(1, columns)
        let rowCount = (entries.count + cols - 1) / cols
        guard tileTitleWidth > 0 else { return Array(repeating: false, count: rowCount) }
        let widthBucket = Int(tileTitleWidth.rounded(.down))
        let scaleBucket = Int((textScale * 100).rounded())
        let language = FlayerL10n.current
        let firstID = entries.first?.id
        let lastID = entries.last?.id
        if let cached = cachedRowTitleReserves,
           cached.filesRevision == filesRevision,
           cached.arrangedRevision == arrangedRevision,
           cached.entryOrdersRevision == entryOrdersRevision,
           cached.filter == filter,
           cached.episodeTitlesRevision == episodeTitlesRevision,
           cached.count == entries.count,
           cached.firstID == firstID,
           cached.lastID == lastID,
           cached.widthBucket == widthBucket,
           cached.columns == cols,
           cached.scaleBucket == scaleBucket,
           cached.language == language {
            return cached.rows
        }
        let widths: [CGFloat]
        if let cached = cachedTitleWidths,
           cached.filesRevision == filesRevision,
           cached.arrangedRevision == arrangedRevision,
           cached.entryOrdersRevision == entryOrdersRevision,
           cached.filter == filter,
           cached.episodeTitlesRevision == episodeTitlesRevision,
           cached.count == entries.count,
           cached.firstID == firstID,
           cached.lastID == lastID,
           cached.scaleBucket == scaleBucket,
           cached.language == language {
            widths = cached.widths
        } else {
            let titles = entries.map { itemData(for: $0).title }
            widths = DriveGridMetrics.titleWidths(titles: titles, textScale: textScale)
            titleWidthMeasureCountForTesting &+= 1
            cachedTitleWidths = (filesRevision, arrangedRevision, entryOrdersRevision, filter, episodeTitlesRevision, entries.count, firstID, lastID, scaleBucket, language, widths)
        }
        let rows = DriveGridMetrics.rowReservesSecondTitleLine(titleWidths: widths, columns: cols, titleWidth: tileTitleWidth)
        cachedRowTitleReserves = (filesRevision, arrangedRevision, entryOrdersRevision, filter, episodeTitlesRevision, entries.count, firstID, lastID, widthBucket, cols, scaleBucket, language, rows)
        return rows
    }

    func entryAppeared(_ id: URL) { visibleEntryIDs.insert(id) }
    func entryDisappeared(_ id: URL) { visibleEntryIDs.remove(id) }

    // MARK: Watch state, picture status, timers

    /// Reads the library state of the listed files (initial folder batch; stale results from an earlier folder are dropped).
    func refreshWatchStates() {
        guard let services, let folder = currentFolderRef else { return }
        if loading && lastListing?.key != folder.url.absoluteString { return }
        let paths = files.filter { $0.kind == .media }.compactMap { libraryPath(of: $0) }
        watchTask?.cancel()
        watchTask = nil
        needsWatchRefreshAfterFullBatch = false
        guard !paths.isEmpty else {
            if lastListing?.key == folder.url.absoluteString { hasFullWatchBatch = true }
            if !watchStates.isEmpty { watchStates = [:]; watchStatesRevision &+= 1; cachedSummary = nil }
            recordFolderFacts()
            return
        }
        let generation = navigationGeneration
        watchTask = Task { [weak self] in
            let states = await services.watch.watchStates(for: paths)
            guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
            self.watchTask = nil
            self.hasFullWatchBatch = true
            if self.watchStates != states {
                self.watchStates = states
                self.watchStatesRevision &+= 1
                self.cachedSummary = nil
            }
            self.recordFolderFacts()
            self.refreshDetail()
            self.detail?.binding.notifyWatchStatesChanged()
            if self.needsWatchRefreshAfterFullBatch {
                self.needsWatchRefreshAfterFullBatch = false
                self.refreshVisibleWatchStates()
            }
        }
    }

    /// After the first folder batch, library change notifications refresh watch states for visible paths only (spec 8),
    /// falling back to the full folder when no view is tracking visible entries. Never cancels an in-flight first full batch.
    func refreshVisibleWatchStates() {
        guard let services, let folder = currentFolderRef else { return }
        if loading && lastListing?.key != folder.url.absoluteString { return }
        if !hasFullWatchBatch {
            if watchTask != nil {
                needsWatchRefreshAfterFullBatch = true
                return
            }
            refreshWatchStates()
            return
        }
        guard !visibleEntryIDs.isEmpty else { refreshWatchStates(); return }
        var ids = visibleEntryIDs
        if let detailID = detail?.entry.id { ids.insert(detailID) }
        let paths = files.filter { $0.kind == .media && ids.contains($0.id) }.compactMap { libraryPath(of: $0) }
        guard !paths.isEmpty else { return }
        watchTask?.cancel()
        let generation = navigationGeneration
        watchTask = Task { [weak self] in
            let updated = await services.watch.watchStates(for: paths)
            guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
            self.watchTask = nil
            var merged = self.watchStates
            for path in paths {
                if let state = updated[path] { merged[path] = state } else { merged.removeValue(forKey: path) }
            }
            if self.watchStates != merged {
                self.watchStates = merged
                self.watchStatesRevision &+= 1
                self.cachedSummary = nil
            }
            self.recordFolderFacts()
            self.refreshDetail()
            self.detail?.binding.notifyWatchStatesChanged()
        }
    }

    /// Follows the picture service's figures while the page is on screen (the caller's task; cancelling it stops the stream).
    func followPictureStatus() async {
        guard let services else { return }
        for await status in services.pictures.statusUpdates() { pictureStatusChanged(status) }
    }

    /// Follows library changes (a mark, playback saving a position) while the page is on screen.
    func followWatchChanges() async {
        guard let services else { return }
        for await _ in await services.watch.changes() { refreshVisibleWatchStates() }
    }

    private func resetPictureBatchForNavigation() {
        doneTask?.cancel(); doneTask = nil; showsReadingDone = false
        let serviceStatus = services?.pictures.status
        let serviceWillBroadcastReset = (serviceStatus?.driveReadsTotal ?? 0) > 0
            || !(serviceStatus?.readFailures.isEmpty ?? true)
        services?.pictures.resetFolderBatch()
        pictureStatus.driveReadsFinished = 0
        pictureStatus.driveReadsTotal = 0
        pictureStatus.readFailures = DrivePictureFailureCounts()
        awaitingFolderBatchReset = serviceWillBroadcastReset
    }

    func pictureStatusChanged(_ status: DrivePictureSessionStatus) {
        if awaitingFolderBatchReset {
            if status.driveReadsTotal == 0 && status.readFailures.isEmpty {
                awaitingFolderBatchReset = false
            } else {
                // Drop stale buffered events from the previous folder until the reset status arrives (code:N4).
                return
            }
        }
        let slowPausedHere = status.isPausedForSlowDrive(currentFolderRef?.source.driveID)
        let finished = pictureStatus.isReading && !status.isReading && status.driveReadsTotal > 0 && !slowPausedHere
        let hasRememberedFailures = !status.isReading && !slowPausedHere && !status.readFailures.isEmpty && !isRoot && !path.isEmpty && detail == nil
        pictureStatus = status
        if status.isReading || slowPausedHere {
            doneTask?.cancel(); doneTask = nil
            // This comes with every picture, and the page hears of every value that is set.
            if showsReadingDone { showsReadingDone = false }
            return
        }
        if finished {
            showsReadingDone = true
            doneTask?.cancel()
            doneTask = nil
            // Keep the finished summary visible while the folder stays open whenever any read ended without a frame.
            guard status.readFailures.isEmpty else { return }
            let sleep = environment.sleep
            doneTask = Task { [weak self] in
                do { try await sleep(DriveFootnote.doneDuration) } catch { return }
                self?.showsReadingDone = false
            }
        } else if hasRememberedFailures {
            doneTask?.cancel()
            doneTask = nil
            showsReadingDone = true
        } else if status.readFailures.isEmpty && status.driveReadsTotal == 0 {
            doneTask?.cancel()
            doneTask = nil
            showsReadingDone = false
        }
    }

    /// Re-evaluates whether the persistent failure footnote should be visible after returning from a detail page (code:N1).
    func syncRememberedFailureFootnote() {
        let slowPausedHere = pictureStatus.isPausedForSlowDrive(currentFolderRef?.source.driveID)
        if !pictureStatus.isReading && !slowPausedHere && !pictureStatus.readFailures.isEmpty && !isRoot && !path.isEmpty && detail == nil {
            doneTask?.cancel(); doneTask = nil
            showsReadingDone = true
        }
    }

    func allowMeteredReads() { services?.pictures.allowMeteredReadsForSession() }

    func answerHistoryNotice(host: DriveBrowserHost) { historyNoticeAnswered.insert(host == .page ? 0 : 1) }
    func historyNoticeIsAnswered(host: DriveBrowserHost) -> Bool { historyNoticeAnswered.contains(host == .page ? 0 : 1) }

    /// 将本文件夹全部标记为已看 / 未看: the direct videos of the folder, not the subfolders. Nothing happens with history off.
    func markFolder(watched: Bool) {
        guard recordsHistory(), let services, let folder = currentFolderRef else { return }
        let sources = files.filter { $0.kind == .media }.compactMap { services.listing.stableSource(for: $0, in: folder) }
        guard !sources.isEmpty else { return }
        let generation = navigationGeneration
        Task { [weak self] in
            let result = await services.watch.setWatched(sources, watched: watched)
            guard let self, !result.historyOff else { return }
            if result.marked.isEmpty {
                if !result.notMarked.isEmpty { self.onMarkRefused?() }
                return
            }
            guard self.navigationGeneration == generation else { return }
            self.refreshWatchStates()
        }
    }

    // MARK: Grid and list: items, selection, pictures, marking (spec 2.3 - 2.5, 3.2, 4)

    /// A listing arrived: remember the folder's facts, read the watch states, count remembered failures, and identify the series.
    private func folderListed() {
        recordFolderFacts()
        refreshWatchStates()
        recountRememberedFailuresForCurrentFolder()
        identifyFolder()
    }

    /// Counts already-remembered failures for the current folder's videos (and kept failed tile models on remount)
    /// outside view-body evaluation so the failure footnote stays accurate without mutating during layout (code:S1, code:N2).
    private func recountRememberedFailuresForCurrentFolder() {
        guard !FlayerSnapshotMode.isActive, snapshotPictures.isEmpty,
              let services, let folder = currentFolderRef, folder.source.isRemote else { return }
        var identities: [DriveFileIdentity] = []
        var seen = Set<String>()
        var known: [DriveFileIdentity: DrivePictureFailure] = [:]
        for model in pictureModels.values {
            guard let failure = DriveTilePicture.countableFailure(in: model.state) else { continue }
            let id = model.request.identity
            known[id] = failure
            if seen.insert(id.cacheKey).inserted { identities.append(id) }
        }
        for entry in files where DriveItemKind(entry) == .video {
            guard let stable = services.listing.stableSource(for: entry, in: folder) else { continue }
            let id = DriveFileIdentity(entry: entry, stable: stable, source: folder.source)
            if seen.insert(id.cacheKey).inserted { identities.append(id) }
        }
        // Drop retired keys even when there is no visible tile. A full navigation reset
        // here would also orphan unchanged siblings still reading in the current folder.
        services.pictures.retainFolderBatch(keeping: seen)
        guard !identities.isEmpty else { return }
        services.pictures.recordRememberedFailures(identities, known: known)
    }

    /// A lazy row can be evaluated with a captured pre-refresh value. Never recreate a model
    /// for a removed row, or replace a new model with an older version of the same URL.
    func listedEntry(for id: URL) -> NetworkShareEntry? {
        listedOffsets[id].map { files[$0] }
    }

    /// Called only when the listing is replaced, never on a failed same-folder reload.
    private func filesChanged(from previous: [NetworkShareEntry]) {
        filesRevision &+= 1
        if !seeding { hasSeededArt = false }
        cachedSummary = nil
        entryLibraryPaths = [:]
        entryStableURLs = [:]
        detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
        listedOffsets.removeAll(keepingCapacity: !files.isEmpty)
        listedOffsets.reserveCapacity(files.count)
        for (index, entry) in files.enumerated() where listedOffsets[entry.id] == nil {
            listedOffsets[entry.id] = index
        }
        carryForwardArrangement(from: previous)
        if !visibleEntryIDs.isEmpty { visibleEntryIDs.formIntersection(listedOffsets.keys) }
        pruneSelectionForCurrentFilter()
        if let focusedID, listedOffsets[focusedID] == nil { self.focusedID = nil }

        let folder = currentFolderRef
        for (id, model) in pictureModels {
            if let entry = listedEntry(for: id), DriveItemKind(entry).isMedia, let folder,
               let fresh = services?.listing.identity(for: entry, in: folder),
               model.request.identity == fresh || model.request.identity.cacheKey == fresh.cacheKey {
                continue
            }
            pictureModels[id] = nil
            model.disappear()
            failedPictureIDs.remove(id)
        }
        // Leave the browsing URL, focus and watch history alone; discard name-derived data
        // only for rows whose name/kind changed or disappeared.
        for old in previous {
            if let fresh = listedEntry(for: old.id), old.name == fresh.name, old.kind == fresh.kind { continue }
            folderPictureModels.removeValue(forKey: old.id)?.disappear()
            folderArtModels.removeValue(forKey: old.id)?.disappear()
            parsedNames[old.id] = nil
        }
        if !failedPictureIDs.isEmpty { failedPictureIDs.formIntersection(listedOffsets.keys) }
        if failedPictures != failedPictureIDs.count { failedPictures = failedPictureIDs.count }
        reconcileDetailAfterListingChange(from: previous)
    }

    /// Rebind a settled order without briefly emptying a large scroll view for a metadata-only
    /// refresh. If the active sort value changed, show the new rows in their old positions only
    /// until the normal off-main sort finishes; never present stale entries from another folder.
    private func carryForwardArrangement(from previous: [NetworkShareEntry]) {
        guard let old = arranged else { return }
        guard !seeding, let folder = currentFolderRef, lastListing?.key == folder.url.absoluteString,
              previous.count == files.count, listedOffsets.count == files.count else {
            arranged = nil
            return
        }
        var settled = old.input.filesRevision == (filesRevision &- 1)
        for (a, b) in zip(previous, files) {
            guard a.id == b.id, a.name == b.name, a.kind == b.kind else {
                arranged = nil
                return
            }
            if (old.input.sort.field == .modified && a.modified != b.modified)
                || (old.input.sort.field == .size && a.size != b.size) { settled = false }
        }
        var input = old.input
        if settled { input.filesRevision = filesRevision }
        arranged = (input, old.entries.compactMap { listedEntry(for: $0.id) })
    }

    func pruneSelection(showsSubtitles: Bool = false) {
        _ = showsSubtitles // subtitle entries are never selectable
        pruneSelectionForCurrentFilter()
    }

    private func pruneSelectionForCurrentFilter() {
        guard !itemSelection.isEmpty else { return }
        let visibleMedia = Set(files.filter { DriveItemKind($0).isMedia && DriveBrowserOrdering.matches($0.name, filter: filter) }.map(\.id))
        itemSelection.prune(keeping: visibleMedia)
    }

    /// The names of the folders above the current one, the farthest first (the parser's context).
    private var parentNames: [String] { Array(path.dropFirst().map(\.title)) }

    private func parsed(_ entry: NetworkShareEntry) -> ParsedMediaTitle {
        if let known = parsedNames[entry.id] { return known }
        let result = MediaTitleParser.parse(name: entry.name, isFolder: false, parents: parentNames)
        parsedNames[entry.id] = result
        return result
    }

    /// The episode number a video's name stands for, nil for a film or an unrecognised name.
    func episode(of entry: NetworkShareEntry) -> Int? {
        guard DriveItemKind(entry) == .video else { return nil }
        return parsed(entry).episode
    }

    func watchState(of entry: NetworkShareEntry) -> DriveWatchState? { libraryPath(of: entry).flatMap { watchStates[$0] } }

    /// Everything a tile or row of `entry` shows.
    func itemData(for entry: NetworkShareEntry) -> DriveItemData {
        let info = DriveItemKind(entry) == .video ? parsed(entry) : nil
        let episode = info?.episode
        return DriveItemData.make(entry: entry, episode: episode, episodeTitle: episode.flatMap { episodeTitles[$0] },
                                  parsedEpisodeTitle: info?.episodeTitle,
                                  watch: watchState(of: entry), folder: folderFacts[entry.url])
    }

    private func recordFolderFacts() {
        guard let folder = currentFolderRef, lastListing?.key == folder.url.absoluteString else { return }
        let videos = files.filter { $0.kind == .media }
        let allWatched = !videos.isEmpty && videos.allSatisfy { watchState(of: $0)?.phase == .watched }
        let facts = DriveFolderFacts(videoCount: videos.count, allWatched: allWatched, folderCount: files.filter { $0.kind == .folder }.count)
        if folderFacts[folder.url] != facts { folderFacts[folder.url] = facts }
    }

    private func cancelLookup(recordForRestart: Bool = false) {
        let hadInFlight = (lookupTask != nil)
        lookupTask?.cancel()
        lookupTask = nil
        lookupRunID &+= 1
        if recordForRestart {
            cancelledLookupNeedsRestart = cancelledLookupNeedsRestart || hadInFlight
        } else {
            cancelledLookupNeedsRestart = false
        }
    }

    /// The online lookup of the folder's series (spec 3.1): one query from the cleaned title, one season request for the episode titles. Only
    /// when history, matching and the current notice acknowledgement allow it; the seam makes no request otherwise.
    private func identifyFolder() {
        cancelLookup()
        folderQuery = nil
        if !episodeTitles.isEmpty { episodeTitles = [:]; episodeTitlesRevision &+= 1; invalidateTitleWidthCaches() }
        guard let services, currentFolderRef != nil, let name = path.last?.title else { return }
        let videos = files.filter { DriveItemKind($0) == .video }
        guard let sample = videos.first(where: { parsed($0).episode != nil }) else { return }
        let parents = parentNames
        let folder = MediaTitleParser.parse(name: name, isFolder: true, parents: Array(parents.dropLast()))
        let parsedSample = parsed(sample)
        var title = parsedSample.title.isEmpty ? folder : parsedSample
        if title.year == nil { title.year = folder.year }
        guard let query = DriveLookupQuery(parsed: title, kind: .series) else { return }
        folderQuery = query
        let season = folder.season ?? parsedSample.season ?? 1
        let policy = lookupPolicy()
        guard policy.allowsOnlineLookup else { return }
        let generation = navigationGeneration
        let runID = lookupRunID &+ 1
        lookupRunID = runID
        lookupTask = Task { [weak self] in
            defer {
                if let self, self.lookupRunID == runID { self.lookupTask = nil }
            }
            guard case .matched(let match) = await services.lookup.lookup(query, policy: policy, includeDetails: false), match.hasEpisodeStills else { return }
            let episodes = await services.lookup.seasonEpisodes(of: match, season: season, policy: policy)
            guard let self, !Task.isCancelled, self.navigationGeneration == generation else { return }
            var titles: [Int: String] = [:]
            for episode in episodes { if let title = episode.title, !title.isEmpty { titles[episode.episode] = title } }
            self.episodeTitles = titles
            self.episodeTitlesRevision &+= 1
            self.invalidateTitleWidthCaches()
        }
    }

    // Pictures

    /// Marks the browser view as mounted on screen (called by DriveBrowserView.onAppear; behaviour:F5, code:S1).
    func browserDidAppear() {
        isBrowserMounted = true
        guard !FlayerSnapshotMode.isActive, snapshotPictures.isEmpty else { return }
        recountRememberedFailuresForCurrentFolder()
        if let latest = services?.pictures.status, !latest.isReading, !latest.readFailures.isEmpty {
            pictureStatusChanged(latest)
        }
    }

    /// Pushes a new picture policy to the picture service and refreshes or clears folder backdrops, series titles and tiles accordingly.
    func applyPicturePolicy(_ policy: DrivePicturePolicy) {
        let becameAllowed = !(lastAppliedPicturePolicy?.allowsOnlineLookup ?? false) && policy.allowsOnlineLookup
        // The stored stills came from the online services too: they go and come back with the permission.
        if let last = lastAppliedPicturePolicy, last.allowsOnlineLookup != policy.allowsOnlineLookup { artRevision &+= 1 }
        lastAppliedPicturePolicy = policy
        services?.pictures.apply(policy)
        if policy.allowsOnlineLookup {
            guard isBrowserMounted else {
                // behaviour:F5: do not trigger folder/tile lookups for a stale folder while the browser is closed.
                if becameAllowed { needsOnlineRefreshOnAppear = true }
                return
            }
            let shouldRefresh = becameAllowed || needsOnlineRefreshOnAppear
            let restartCancelled = cancelledLookupNeedsRestart
            needsOnlineRefreshOnAppear = false
            cancelledLookupNeedsRestart = false
            for model in folderPictureModels.values where model.isVisible { model.appear() }
            if shouldRefresh {
                if !isRoot, !files.isEmpty, episodeTitles.isEmpty { identifyFolder() }
                for model in pictureModels.values {
                    if case .picture(let pic) = model.state, pic.kind == .onlineStill || pic.kind == .onlineBackdrop { continue }
                    model.reset()
                }
                onlineLookupAllowedRevision &+= 1
            } else if restartCancelled {
                if !isRoot, !files.isEmpty, episodeTitles.isEmpty { identifyFolder() }
            }
        } else {
            needsOnlineRefreshOnAppear = false
            cancelLookup()
            for model in folderPictureModels.values { model.clearForPolicyChange() }
        }
    }

    // MARK: The library's pictures

    /// The picture of a source's tile.
    enum SourcePicture: Equatable {
        case none
        case films(DriveFolderArt.Answer)
    }

    /// What one question to the library rests on. The order, the filter and the layout of a listing are not part of it.
    struct ArtInput: Equatable {
        var folder: URL?
        var files = 0
        var places: [DriveArtPlace] = []
        var revision: UInt64 = 0
    }

    func artInput(places: [DriveArtPlace]) -> ArtInput {
        guard isRoot else { return ArtInput(folder: currentFolderRef?.url, files: filesRevision, revision: artRevision) }
        return ArtInput(places: places, revision: artRevision)
    }

    /// Follows the library while the browser is on screen: one ear for the page, none for a row or a tile.
    func followLibraryArt() async {
        guard let services else { return }
        var isFirst = true
        for await _ in services.art.revisions() {
            // The first number is no news: the page asks when it appears.
            if !isFirst { artRevision &+= 1 }
            isFirst = false
        }
    }

    /// Asks the library once about everything this level shows.
    func readLibraryArt(_ input: ArtInput) async {
        guard let services, !hasSeededArt else { return }
        if let folder = input.folder { await readFolderArt(folder, input: input, from: services.art) }
        else if !input.places.isEmpty { await readSourceArt(input.places, from: services.art) }
    }

    private func readFolderArt(_ folder: URL, input: ArtInput, from art: any DriveLibraryArtProviding) async {
        let folders = files.filter { $0.kind == .folder }
        guard !folders.isEmpty else { return }
        let levels = path.compactMap { crumb in folderRef(for: crumb).map { DriveArtLevel(url: $0.url, name: crumb.title) } }
        let choices = await art.choices(below: folder, children: folders, levels: levels)
        guard !Task.isCancelled else { return }
        let stills = await Self.stills(for: Array(choices.choices.values), from: art)
        guard !Task.isCancelled, currentFolderRef?.url == folder, filesRevision == input.files else { return }
        let seasons = seasons(of: folders, choices.choices), last = folderAnswers
        folderAnswers = Dictionary(folders.compactMap { entry -> (URL, DriveFolderArt.Answer)? in
            guard let choice = choices[entry.url] else {
                // Not known yet: it stays as it is, and its name is not looked up online either.
                return choices.isComplete ? (entry.url, .init()) : last[entry.url].map { (entry.url, $0) }
            }
            var answer = Self.answer(choice, stills)
            answer.season = seasons[entry.url]
            return (entry.url, answer)
        }, uniquingKeysWith: { first, _ in first })
        for (id, model) in folderArtModels { if let answer = folderAnswers[id] { model.take(answer) } }
    }

    private func readSourceArt(_ places: [DriveArtPlace], from art: any DriveLibraryArtProviding) async {
        let choices = await art.choices(at: places)
        guard !Task.isCancelled else { return }
        let stills = await Self.stills(for: Array(choices.choices.values), from: art)
        guard !Task.isCancelled else { return }
        let next = Dictionary(places.compactMap { place -> (String, SourcePicture)? in
            guard let choice = choices[place.id] else {
                return choices.isComplete ? (place.id, SourcePicture.none) : sourcePictures[place.id].map { (place.id, $0) }
            }
            let answer = Self.answer(choice, stills)
            return (place.id, answer.isEmpty ? SourcePicture.none : .films(answer))
        }, uniquingKeysWith: { first, _ in first })
        if next != sourcePictures { sourcePictures = next }
    }

    /// A still only for what stands alone; the films of a collage show their posters.
    private static func stills(for choices: [DriveArtChoice], from art: any DriveLibraryArtProviding) async -> [String: URL] {
        let questions = Array(Set(choices.filter { $0.films.count == 1 }.map { $0.films[0].still }))
        return questions.isEmpty ? [:] : await art.stills(questions)
    }

    private static func answer(_ choice: DriveArtChoice, _ stills: [String: URL]) -> DriveFolderArt.Answer {
        .init(still: choice.films.count == 1 ? stills[choice.films[0].still.key] : nil, posters: choice.films.compactMap(\.poster))
    }

    /// Folders that would all have the same picture say which season they are, where their names do.
    private func seasons(of folders: [NetworkShareEntry], _ choices: [URL: DriveArtChoice]) -> [URL: Int] {
        let alone = folders.filter { choices[$0.url]?.isSingle == true }
        var found: [URL: Int] = [:]
        for group in Dictionary(grouping: alone, by: { choices[$0.url]!.films[0].key }).values where group.count > 1 {
            for entry in group { found[entry.url] = MediaTitleParser.parse(name: entry.name, isFolder: true, parents: parentNames).season }
        }
        return found
    }

    /// The picture of a folder's tile or row: the library's, else the one `folderPictureModel` finds.
    func folderArtModel(for entry: NetworkShareEntry) -> DriveFolderArt? {
        guard entry.kind == .folder else { return nil }
        if let known = folderArtModels[entry.id] { return known }
        let online = folderPictureModel(for: entry)
        guard services != nil || online != nil else { return nil }
        let model = DriveFolderArt(online: online, answer: services == nil ? .init() : folderAnswers[entry.id]) { [weak self] in self?.tilePixelWidth ?? DriveFrameDecoder.pixelWidth }
        folderArtModels[entry.id] = model
        return model
    }

    /// The series backdrop model of a visible folder tile (spec 2.3): obeys policy, 250 ms stay-visible delay, shared
    /// 60-request gate, cancel on disappear, 96 MiB cache shared with media server posters, and sends only the parser's cleaned folder title.
    func folderPictureModel(for entry: NetworkShareEntry) -> DriveFolderPicture? {
        guard entry.kind == .folder else { return nil }
        if let known = folderPictureModels[entry.id] { return known }
        let model: DriveFolderPicture
        if snapshotFolderBackdrops[entry.id] != nil || snapshotAwaitedFolders.contains(entry.id) {
            model = DriveFolderPicture(query: nil, lookup: NoDriveOnlineLookup(), policy: { DrivePicturePolicy() },
                                       sleep: { _ in }, decode: { _, _ in nil }, fixed: snapshotFolderBackdrops[entry.id],
                                       awaitedForSnapshot: snapshotAwaitedFolders.contains(entry.id))
        } else {
            guard let services else { return nil }
            guard let query = DriveFolderLookupRule.query(forFolderName: entry.name, parents: parentNames) else { return nil }
            let cache = posterCache
            model = DriveFolderPicture(
                query: query, lookup: services.lookup,
                policy: { [weak self] in self?.lookupPolicy() ?? DrivePicturePolicy(preferences: FlayerPreferencesStore.shared.value, networkMediaOpen: false) },
                sleep: environment.sleep,
                decode: { [weak self] cacheKey, data in
                    let width = self?.tilePixelWidth ?? DriveFrameDecoder.pixelWidth
                    let key = PosterImageKey(path: cacheKey, pixelWidth: width)
                    if let hit = cache.image(for: key) { return hit }
                    guard let decoded = await Task.detached(priority: .utility, operation: { DriveFrameDecoder.decode(data: data, pixelWidth: width) }).value else { return nil }
                    let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
                    cache.insert(image, cost: decoded.cost, for: key)
                    return image
                },
                cachedImage: { [weak self] cacheKey in
                    cache.image(for: PosterImageKey(path: cacheKey, pixelWidth: self?.tilePixelWidth ?? DriveFrameDecoder.pixelWidth))
                },
                gate: requestGate)
        }
        folderPictureModels[entry.id] = model
        return model
    }

    /// The picture model of a video's tile or row, created when the tile first asks. Nil for anything that is not a video or audio file, or when
    /// the entry has no stable source. `order` is the position in the listing (the service starts visible requests in ascending order).
    func pictureModel(for requested: NetworkShareEntry, order: Int) -> DriveTilePicture? {
        guard let entry = listedEntry(for: requested.id) else { return nil }
        // filesChanged has already checked the retained model's image key against this listing.
        if let known = pictureModels[entry.id] { return known }
        let kind = DriveItemKind(entry)
        guard kind.isMedia else { return nil }
        let model: DriveTilePicture
        if let fixed = snapshotPictures[entry.id] {
            let request = DrivePictureRequest(identity: DriveFileIdentity(source: .remote(driveID: "fixture"), libraryPath: entry.url.absoluteString, size: entry.size, modified: entry.modified),
                                              source: MediaSource(url: entry.url), order: order)
            model = DriveTilePicture(request: request, service: GeneratedOnlyDrivePictureService(), sleep: { _ in }, decode: { _ in nil }, fixed: fixed)
        } else {
            guard let services, let folder = currentFolderRef, let stable = services.listing.stableSource(for: entry, in: folder) else { return nil }
            let info = parsed(entry)
            let request = DrivePictureRequest(identity: DriveFileIdentity(entry: entry, stable: stable, source: folder.source), source: stable,
                                              isAudio: kind == .audio, title: folderQuery, season: info.season, episode: info.episode, order: order)
            let cache = posterCache
            let entryID = entry.id
            model = DriveTilePicture(request: request, service: services.pictures, sleep: environment.sleep, decode: { [weak self] picture in
                let width = self?.tilePixelWidth ?? DriveFrameDecoder.pixelWidth
                let key = PosterImageKey(path: picture.cacheKey, pixelWidth: width)
                if let hit = cache.image(for: key) { return hit }
                let data = picture.imageData
                guard let decoded = await Task.detached(priority: .utility, operation: { DriveFrameDecoder.decode(data: data, pixelWidth: width) }).value,
                      !Task.isCancelled else { return nil }
                let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
                cache.insert(image, cost: decoded.cost, for: key)
                return image
            }, isCurrent: { [weak self] model in
                // A URL and even the same image key can disappear and return in one render.
                self?.pictureModels[entryID] === model
            }, changed: { [weak self] next in
                let failed: Bool
                switch next {
                case .noData, .generated(.failed): failed = true
                default: failed = false
                }
                self?.updateFailedPicture(id: entryID, failed: failed)
            }, gate: requestGate)
        }
        pictureModels[entry.id] = model
        if model.hasFailed { updateFailedPicture(id: entry.id, failed: true) }
        return model
    }

    /// The grid has tiles of this width. Pictures that are in sight are decoded again when they are too small for it; smaller tiles keep
    /// what they have.
    func showTiles(pictureWidth: CGFloat) {
        guard pictureWidth > 0 else { return }
        let old = tilePixelWidth
        tilePixelWidth = DriveFrameDecoder.pixelWidth(drawnAt: pictureWidth)
        guard tilePixelWidth > old else { return }
        pictureModels.values.forEach { $0.sharpen() }
        folderArtModels.values.forEach { $0.sharpen() }
    }

    private func updateFailedPicture(id: URL, failed: Bool) {
        if failed { failedPictureIDs.insert(id) } else { failedPictureIDs.remove(id) }
        if failedPictures != failedPictureIDs.count { failedPictures = failedPictureIDs.count }
    }

    /// True when the folder has either a failed visible tile model or any failure counted in the folder footnote
    /// (including off-screen videos without tile models, t25-fix2:S3).
    var hasFailedPicturesToRetry: Bool {
        failedPictures > 0 || !pictureStatus.readFailures.isEmpty
    }

    /// Resets the list tile model and clears its failed-tile tracking when a single file is re-read from the detail
    /// page so returning to the list does not re-count the stale failure or leave a stale chip (t25-fix2:S1).
    func resetTilePictureAfterReadAgain(for entryID: URL) {
        pictureModels[entryID]?.reset()
        updateFailedPicture(id: entryID, failed: false)
    }

    /// 重新读取画面: forgets EVERY counted failure of the shown folder (both tiles with models and off-screen
    /// videos whose failure is counted in the footnote) and restarts visible failed tiles (t25-fix2:S3).
    func readFailedPicturesAgain() {
        var failedModels: [DriveTilePicture] = []
        var identities: [DriveFileIdentity] = []
        var seenKeys = Set<String>()
        for model in pictureModels.values where model.hasFailed {
            failedModels.append(model)
            if seenKeys.insert(model.request.identity.cacheKey).inserted {
                identities.append(model.request.identity)
            }
        }
        if let services, let folder = currentFolderRef {
            let countedKeys = services.pictures.countedFailureCacheKeys
            if !countedKeys.isEmpty {
                for entry in files where DriveItemKind(entry) == .video {
                    guard let identity = services.listing.identity(for: entry, in: folder) else { continue }
                    if countedKeys.contains(identity.cacheKey), seenKeys.insert(identity.cacheKey).inserted {
                        identities.append(identity)
                    }
                }
            }
        }
        guard !identities.isEmpty else { return }
        services?.pictures.readAgain(identities)
        for model in failedModels { model.reset() }
        failedPictureIDs.removeAll()
        if failedPictures != 0 { failedPictures = 0 }
    }

    /// Remembers a drive entry's identity across its played, entry and stable URLs so successful playback can clear no-data memory (tog:S2).
    private func rememberPlaybackIdentity(for entry: NetworkShareEntry, playedURL: URL) {
        guard let services, let folder = currentFolderRef,
              let identity = services.listing.identity(for: entry, in: folder) else { return }
        if recentPlayedIdentities.count > 64 { recentPlayedIdentities.removeAll(keepingCapacity: true) }
        let record = (entryID: entry.id, identity: identity)
        recentPlayedIdentities[playedURL] = record
        recentPlayedIdentities[entry.url] = record
        if let stable = entryStableURLs[entry.id] ?? services.listing.stableSource(for: entry, in: folder)?.url {
            recentPlayedIdentities[stable] = record
        }
    }

    /// Clears a file's 24 h no-data/failure memory when playback succeeds (from detail "仍然播放", double-click, Return, etc.) and re-reads its tile (tog:S2).
    func playbackSucceeded(url: URL) {
        guard let services else { return }
        let match: (entryID: URL, identity: DriveFileIdentity)? = {
            if let remembered = recentPlayedIdentities[url] { return remembered }
            guard let folder = currentFolderRef else { return nil }
            let candidates = files.isEmpty ? (lastListing?.entries ?? []) : files
            if let entry = candidates.first(where: { $0.url == url || entryStableURLs[$0.id] == url }),
               let identity = services.listing.identity(for: entry, in: folder) {
                return (entry.id, identity)
            }
            if let detailEntry = detail?.entry,
               detailEntry.url == url || entryStableURLs[detailEntry.id] == url,
               let identity = services.listing.identity(for: detailEntry, in: folder) {
                return (detailEntry.id, identity)
            }
            return nil
        }()
        guard let match else { return }
        // A delayed playback notification for an older version must not retry/clear its successor.
        if let current = listedEntry(for: match.entryID), let folder = currentFolderRef {
            guard let identity = services.listing.identity(for: current, in: folder),
                  identity == match.identity || identity.cacheKey == match.identity.cacheKey else { return }
        }
        let tile = pictureModels[match.entryID]
        let cached = services.pictures.cachedState(for: match.identity)
        let tileHasPicture: Bool = {
            if case .picture = tile?.state { return true }
            return false
        }()
        let cachedIsPicture: Bool = {
            if case .picture = cached { return true }
            return false
        }()
        let hadFailure = tile?.hasFailed == true || failedPictureIDs.contains(match.entryID)
            || cached == .noData || (cached.map { if case .generated(.failed) = $0 { return true }; return false } ?? false)
        // Clear any persisted 24 h failure for this played file without disturbing a valid cached picture.
        if hadFailure || (!tileHasPicture && !cachedIsPicture) {
            services.pictures.readAgain([match.identity])
        }
        if hadFailure || detail?.entry.id == match.entryID {
            if let tile, tile.hasFailed { tile.reset() }
            updateFailedPicture(id: match.entryID, failed: false)
            if detail?.entry.id == match.entryID {
                clearedNoDataEntryID = match.entryID
                clearedNoDataRevision &+= 1
            }
        }
    }

    /// Tears down transient browser session resources when the browser view leaves screen (tog:S4, behaviour:F5).
    func endBrowserSession() {
        isBrowserMounted = false
        hasKeyboardItemFocus = false
        doneTask?.cancel(); doneTask = nil; showsReadingDone = false
        awaitingFolderBatchReset = false
        disarmDoubleClick()
        cancelSignIn()
        cancelLookup(recordForRestart: true)
        posterRequests.values.forEach { $0.cancel() }
        posterRequests.removeAll()
        posterCache.removeAll()
        detailUnitDiscoverer.clearCache()
        services?.pictures.endSession()
        pictureStatus = services?.pictures.status ?? DrivePictureSessionStatus()
    }

    // Clicks and selection

    /// The media entries of the shown (ordered, filtered) list: what a range selection runs over.
    private func selectableIDs(in ordered: [NetworkShareEntry]) -> [URL] {
        ordered.compactMap { $0.kind == .media && isCurrentActionEntry($0) ? $0.id : nil }
    }

    /// A click on an item: the rule of spec 2.5 decides, this does it.
    func click(_ entry: NetworkShareEntry, command: Bool, shift: Bool, clickCount: Int, in ordered: [NetworkShareEntry], mediaIsOpen: Bool, fromMouse: Bool = false) {
        guard isCurrentActionEntry(entry) else { return }
        let kind = DriveItemKind(entry)
        let action = DriveClickRule.action(kind: kind, command: command, shift: shift, clickCount: clickCount,
                                           hasDetailPage: openDetail != nil, mediaIsOpen: mediaIsOpen)
        armedDoubleClick = nil
        if kind.isMedia { focusedID = entry.id }
        switch action {
        case .toggleSelection: itemSelection.toggle(entry.id)
        case .extendSelection: itemSelection.extend(to: entry.id, in: selectableIDs(in: ordered))
        case .openDetail:
            itemSelection.clear()
            openDetail?(entry)
            if fromMouse, clickCount == 1, detail?.entry == entry {
                armedDoubleClick = ArmedDriveDoubleClick(entry: entry, ordered: ordered, armedAt: doubleClickClock())
            }
        case .openFolder, .loadSubtitle: itemSelection.clear(); activate(entry)
        case .play: itemSelection.clear(); playQueue(entry, queue: ordered, fromStart: false)
        case .nothing: break
        }
    }

    func selectAll(in ordered: [NetworkShareEntry]) { itemSelection.selectAll(selectableIDs(in: ordered)) }
    func clearSelection() { itemSelection.clear() }

    /// The selected entries in the order shown.
    func selectedEntries(in ordered: [NetworkShareEntry]) -> [NetworkShareEntry] {
        ordered.filter { itemSelection.contains($0.id) && $0.kind == .media && isCurrentActionEntry($0) }
    }

    // Playing

    /// 播放所选: the selection becomes the queue in listing order and the first video opens.
    func playSelection(in ordered: [NetworkShareEntry]) {
        let chosen = selectedEntries(in: ordered)
        guard let first = chosen.first else { return }
        itemSelection.clear()
        playQueue(first, queue: chosen, fromStart: false)
    }

    /// 从头播放.
    func playFromStart(_ entry: NetworkShareEntry, queue: [NetworkShareEntry]? = nil) {
        guard let rows = playbackRows(for: entry, queue: queue) else { return }
        itemSelection.clear()
        playValidatedQueue(entry, queue: rows, fromStart: true)
    }

    // Marking

    /// 标记为已看 / 未看 for videos: one call through the seam. Nothing happens with history off (the controls are disabled and the store refuses).
    func mark(_ entries: [NetworkShareEntry], watched: Bool) {
        guard recordsHistory(), let services, let folder = currentFolderRef else { return }
        let targets = DriveMarkRules.markable(entries).filter { isCurrentActionEntry($0) }
        guard !targets.isEmpty else { return }
        let generation = navigationGeneration
        Task { [weak self] in
            guard let self, self.navigationGeneration == generation, self.currentFolderRef == folder, self.recordsHistory() else { return }
            let sources = targets.compactMap { self.isCurrentActionEntry($0) ? services.listing.stableSource(for: $0, in: folder) : nil }
            guard !sources.isEmpty else { return }
            let result = await services.watch.setWatched(sources, watched: watched)
            guard !result.historyOff else { return }
            if result.marked.isEmpty {
                if !result.notMarked.isEmpty { self.onMarkRefused?() }
                return
            }
            guard self.navigationGeneration == generation else { return }
            self.refreshWatchStates()
            self.detail?.binding.notifyWatchStatesChanged()
        }
    }

    /// 标记为已看 / 未看 from a drive detail row or header (current folder, captured binding folder, or discovered unit).
    /// Uses `capturedFolder` (when provided by the detail binding) before falling back to `currentFolderRef`, and reports
    /// every refusal via `onMarkRefused` ("无法更新观看状态") instead of returning silently (070-decision §6).
    func markDetailEntry(_ entry: NetworkShareEntry, in capturedFolder: DriveFolderRef? = nil, stableSource: MediaSource?, watched: Bool) {
        guard recordsHistory(), let services else {
            onMarkRefused?()
            return
        }
        guard DriveMarkRules.markable([entry]).isEmpty == false else {
            onMarkRefused?()
            return
        }
        let folder = capturedFolder ?? currentFolderRef
        let source = stableSource ?? folder.flatMap { services.listing.stableSource(for: entry, in: $0) }
        guard let source else {
            onMarkRefused?()
            return
        }
        let generation = navigationGeneration
        Task { [weak self] in
            let result = await services.watch.setWatched([source], watched: watched)
            guard let self else { return }
            if result.historyOff || result.marked.isEmpty {
                self.onMarkRefused?()
                return
            }
            guard self.navigationGeneration == generation else { return }
            self.refreshWatchStates()
            self.detail?.binding.notifyWatchStatesChanged()
        }
    }

    func markSelection(in ordered: [NetworkShareEntry], watched: Bool) {
        let targets = selectedEntries(in: ordered)
        guard !targets.isEmpty else { return }
        mark(targets, watched: watched)
        itemSelection.clear()
    }

    /// 将文件夹内全部标记为已看 / 未看 for a folder of the list: its direct videos (not its subfolders), listed through the seam.
    func markVideos(inFolder entry: NetworkShareEntry, watched: Bool) {
        guard recordsHistory(), let services, let folder = currentFolderRef,
              entry.kind == .folder, isCurrentActionEntry(entry) else { return }
        let child = folder.child(entry)
        let generation = navigationGeneration
        Task { [weak self] in
            guard let self else { return }
            @MainActor func stillCurrent() -> Bool {
                self.navigationGeneration == generation && self.currentFolderRef == folder && self.isCurrentActionEntry(entry)
            }
            guard stillCurrent(), self.recordsHistory(),
                  let listed = try? await services.listing.list(child), stillCurrent(), self.recordsHistory() else { return }
            let sources = DriveMarkRules.markable(listed).compactMap { services.listing.stableSource(for: $0, in: child) }
            guard !sources.isEmpty else { return }
            let result = await services.watch.setWatched(sources, watched: watched)
            guard stillCurrent(), !result.historyOff else { return }
            if result.marked.isEmpty && !result.notMarked.isEmpty {
                self.onMarkRefused?()
                return
            }
            if !result.marked.isEmpty { self.refreshWatchStates() }
            if !result.marked.isEmpty || result.notMarked.isEmpty {
                let allWatched = watched && result.notMarked.isEmpty && result.marked.count == sources.count
                self.folderFacts[entry.url] = DriveFolderFacts(videoCount: sources.count, allWatched: allWatched,
                                                                folderCount: listed.filter { $0.kind == .folder }.count)
            }
        }
    }

    /// What 显示 › 标记为已看 / 标记为未看 (⌘⇧U) does now: it acts on the selection, else on the video clicked last, and says which way it marks.
    func markMenu(in ordered: [NetworkShareEntry]) -> (markWatched: Bool, isEnabled: Bool) {
        let targets = markTargets(in: ordered)
        let target = DriveMarkRules.menuTarget(states: targets.map { watchState(of: $0)?.phase ?? .unwatched })
        return (target.markWatched, target.isEnabled && recordsHistory())
    }

    private func markTargets(in ordered: [NetworkShareEntry]) -> [NetworkShareEntry] {
        if let detail { return [detail.entry] }
        if !itemSelection.isEmpty { return selectedEntries(in: ordered) }
        return ordered.filter { $0.id == focusedID && $0.kind == .media && isCurrentActionEntry($0) }
    }

    func markFromMenu(in ordered: [NetworkShareEntry]) {
        let target = markMenu(in: ordered)
        guard target.isEnabled else { return }
        mark(markTargets(in: ordered), watched: target.markWatched)
    }

    private func loadingChanged() {
        phaseTask?.cancel()
        guard !seeding else { return }
        guard loading else { phase = .idle; return }
        phase = .quiet
        let sleep = environment.sleep
        phaseTask = Task { [weak self] in
            do { try await sleep(DriveListingPhase.skeletonDelay) } catch { return }
            guard let self, self.loading else { return }
            self.phase = .skeleton
            do { try await sleep(DriveListingPhase.slowDelay) } catch { return }
            guard self.loading else { return }
            self.phase = .slow
        }
    }

    // MARK: Navigation

    func navigate(to index: Int) {
        guard path.indices.contains(index), index < path.count - 1 else { return }
        armedDoubleClick = nil
        detail = nil
        navigationGeneration &+= 1
        resetPictureBatchForNavigation()
        lastListing = nil; arranged = nil; entryOrders = [:]; cachedSummary = nil
        watchTask?.cancel(); watchTask = nil; hasFullWatchBatch = false; needsWatchRefreshAfterFullBatch = false
        detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
        cancelLookup()
        path = Array(path.prefix(index + 1))
        filter = ""; isFilterFieldOpen = false
        reload()
    }

    func reload() {
        switch path.last?.target {
        case .folder(let url): loadFolder(url)
        case .library(let parent): loadLibrary(parent)
        case .remote(let folder):
            if case .drive(let id)? = selection { if let provider = drive(id) { loadRemote(provider, folder) } else { begin(nil) } }
        case nil: break
        }
    }

    private func begin(_ place: Place?) {
        task?.cancel(); task = nil
        armedDoubleClick = nil
        detail = nil
        navigationGeneration &+= 1
        resetPictureBatchForNavigation()
        filter = ""; isFilterFieldOpen = false; disconnected = false; watchStates = [:]; watchStatesRevision &+= 1
        lastListing = nil; arranged = nil; entryOrders = [:]; entryLibraryPaths = [:]; entryStableURLs = [:]; cachedSummary = nil
        visibleEntryIDs.removeAll()
        watchTask?.cancel(); watchTask = nil; hasFullWatchBatch = false; needsWatchRefreshAfterFullBatch = false
        detailRefreshTask?.cancel(); detailRefreshTask = nil; detailRefreshSequence &+= 1
        cancelLookup()
        itemSelection.clear(); focusedID = nil; episodeTitles = [:]; episodeTitlesRevision &+= 1; invalidateTitleWidthCaches(); folderQuery = nil
        pictureModels.values.forEach { $0.disappear() }; pictureModels = [:]
        folderPictureModels.values.forEach { $0.disappear() }; folderPictureModels = [:]
        folderArtModels.values.forEach { $0.disappear() }; folderArtModels = [:]; folderAnswers = [:]
        snapshotFolderBackdrops = [:]; parsedNames = [:]; failedPictureIDs.removeAll(); failedPictures = 0
        selection = place; form = nil; error = nil; loading = false
        files = []; items = []; resume = []; totalItems = 0; path = []
        client = nil; posterCache.removeAll(); posterRequests.values.forEach { $0.cancel() }; posterRequests = [:]
        driveIssue = nil; footnote = nil; driveNote = nil
        if !preparingDriveTokens.isEmpty {
            preparingDriveTokens.removeAll()
            syncStartingDriveRows()
        }
    }

    static func message(_ error: Error) -> String {
        (error as? FlayerError)?.message ?? FL("操作失败，请重试")
    }
}

// MARK: - Sizing helpers

/// The measurements the browser's forms and the tests that guard them use. The view itself is `DriveBrowserView`.
enum NASBrowserView {
    /// What a `FlayerSidebarRow` adds around its title: sidebar padding, row padding, symbol, icon/spacer gaps, and slack.
    static let sidebarRowChrome: CGFloat = FlayerSpace.sm * 2 + FlayerSpace.control * 2 + FlayerMetrics.sidebarRowGlyph + FlayerSpace.control * 2 + 4

    static func sidebarWidth(titles: [String], note: String, textScale: CGFloat) -> CGFloat {
        let chrome = max(FlayerSidebarSizing.chrome(outerPadding: FlayerSpace.sm), sidebarRowChrome)
        let rows = FlayerFit.sidebarWidth(labels: titles, font: FlayerFit.nsFont(.rowLabel, scale: textScale, emphasized: true),
                                          minimum: FlayerMetrics.driveSidebarWidth, maximum: FlayerFit.SidebarMaximum.drives,
                                          chrome: chrome)
        let noteWidth = FlayerFit.textWidth(note, font: FlayerFit.nsFont(.cardCaption, scale: textScale)) + FlayerSpace.sm * 2 + FlayerSpace.control * 2 + 2
        return min(max(rows, ceil(noteWidth)), FlayerFit.SidebarMaximum.drives)
    }

    static func formColumnWidth(placeholders: [String], sidebarWidth: CGFloat, textScale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.body, scale: textScale)
        let widest = placeholders.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        let pane = FlayerMetrics.driveBrowserWidth - sidebarWidth - 1 - FlayerSpace.xl * 2
        return min(max(FlayerMetrics.driveFormColumnWidth, ceil(widest + fieldChrome)), min(formColumnMaximum, pane))
    }

    static let formColumnMaximum: CGFloat = 520
    /// What a field adds around its placeholder: padding, the leading symbol and the gap.
    static let fieldChrome: CGFloat = 76
}

/// A library item as a poster tile: 2:3 for the library and for 继续观看 alike, with its watched progress on the bottom edge.
struct NASPosterCard: View {
    let item: MediaServerItem
    let state: NASBrowserState
    /// The pointer or the keyboard is at the tile, whose poster is there: its picture may go onto the ground.
    var rest: ((MediaServerItem, _ poster: @escaping () -> NSImage?) -> Void)?
    var leave: (MediaServerItem) -> Void = { _ in }
    /// The observable state of this tile: its poster. Whether something is at the tile changes nothing that is drawn here.
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)
    @StateObject private var hovering = FlayerLocal(false)
    @FocusState private var isFocused: Bool

    var body: some View {
        FlayerPosterTile(title: item.displayTitle, caption: item.productionYear.map { String($0) }, image: poster.value,
                         progress: progress, placeholderSymbol: item.isFolder ? "folder" : "film") { state.activate(item) }
            .frame(maxWidth: .infinity)
            .flayerLayoutProbe("nas.library.poster.\(item.id)")
            .focused($isFocused)
            .onHover { hovering.value = $0; follow() }
            .onChange(of: isFocused) { follow() }
            .onDisappear { leave(item) }
            .task(id: item.id) { poster.value = await state.poster(for: item); follow() }
    }

    private func follow() {
        guard hovering.value || isFocused else { return leave(item) }
        if poster.value != nil { rest?(item) { [poster] in poster.value } }
    }

    private var progress: Double? {
        guard let resume = item.resumeSeconds, let total = item.runTimeSeconds, total > 0 else { return nil }
        return min(1, resume / total)
    }
}

/// The panel host's frame: the glass panel of the overlay family (radius 18, the stronger underlay for text over the picture, the panel shadow).
struct DriveBrowserPanelFrame: ViewModifier {
    let size: CGSize

    func body(content: Content) -> some View {
        content
            .frame(width: size.width, height: size.height)
            .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
            .flayerShadow(.panel)
    }
}

/// The poster grid of a Jellyfin / Emby library level (继续观看 wraps into the same grid as the library: a plain wheel scrolls the page).
struct NASLibraryGrid: View {
    @ObservedObject var state: NASBrowserState

    let innerWidth: CGFloat
    /// The page has the wall of the window's layout, whose posters have one width; the panel divides its own width.
    var frame: RoomLayout.Frame?
    /// The page's ground follows the item the pointer or the keyboard rests on; the panel has no ground.
    var rest: ((MediaServerItem, _ poster: @escaping () -> NSImage?) -> Void)?
    var leave: (MediaServerItem) -> Void = { _ in }

    // Just below the next wall breakpoint, one extra column's width and gap is shared among the current columns.
    // The share is largest in the fewest columns. This upper bound also sizes the fetched and decoded image.
    nonisolated static let maximumTileWidth = FlayerMetrics.homeTileMin
        + (FlayerMetrics.homeTileMin + FlayerMetrics.homeTileGap) / CGFloat(FlayerMetrics.homeMinimumColumns)

    // Use the wall's breakpoints, then divide the actual page or overlay width among its columns.
    static func columns(innerWidth: CGFloat) -> [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 1), spacing: FlayerMetrics.homeTileGap, alignment: .top),
              count: HomeLayout.columnCount(innerWidth: innerWidth))
    }

    private var posterColumns: [GridItem] {
        guard let frame else { return Self.columns(innerWidth: innerWidth) }
        return Array(repeating: GridItem(.fixed(frame.wall.posterWidth), spacing: frame.pictureGap, alignment: .top), count: frame.wall.columns)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            if !state.resume.isEmpty {
                FlayerSectionHeader(title: FL("继续观看"), count: nil, titleStyle: .title)
                // 继续观看 wraps into the same grid as the library: a plain wheel scrolls the page, there is no horizontal row.
                LazyVGrid(columns: posterColumns, alignment: .leading, spacing: FlayerMetrics.homeTileGap) {
                    ForEach(state.resume) { item in NASPosterCard(item: item, state: state, rest: rest, leave: leave) }
                }
                FlayerSectionHeader(title: FL("媒体库"), count: nil, titleStyle: .title)
                    .padding(.top, FlayerMetrics.homeTileGap - FlayerSpace.sm)
            }
            LazyVGrid(columns: posterColumns,
                      alignment: .leading, spacing: FlayerMetrics.homeTileGap) {
                ForEach(state.items) { item in NASPosterCard(item: item, state: state, rest: rest, leave: leave) }
            }
            if state.items.count < state.totalItems {
                HStack { Spacer(); FlayerPillButton(title: FL("加载更多"), style: .secondary, isEnabled: !state.loading) { state.loadMore() }; Spacer() }
            }
            if state.items.isEmpty, !state.loading {
                FlayerEmptyState(symbol: "film.stack", title: FL("这里没有内容"))
            }
        }
    }
}

/// The root page's block when nothing is added yet.
struct NASRootEmpty: View {
    let addServer: () -> Void
    let addShare: () -> Void
    var body: some View { NASEmptyChoice(addServer: addServer, addShare: addShare) }
}

/// The right pane before anything is chosen: the composed empty block with the two ways to add a source.
private struct NASEmptyChoice: View {
    let addServer: () -> Void
    let addShare: () -> Void

    var body: some View {
        FlayerEmptyState(symbol: "server.rack", title: FL("选择网络卷、SMB 共享或媒体服务器"),
                         message: FL("SMB 由 macOS 挂载，密码由系统管理；Jellyfin / Emby 请求服务器提供原始文件直接播放。"),
                         actionTitle: FL("添加服务器…"), action: addServer, actionStyle: .prominent,
                         scale: .adaptive, secondActionTitle: FL("添加共享…"), secondAction: addShare, secondActionStyle: .secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NASAddServerForm: View {
    @ObservedObject var state: NASBrowserState
    let store: FlayerPreferencesStore
    var showsTitle = true
    @StateObject private var address = FlayerLocal("")
    @StateObject private var userName = FlayerLocal("")
    @StateObject private var password = FlayerLocal("")

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if showsTitle { Text(FL("添加 Jellyfin / Emby 服务器")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary) }
            FlayerTextField(placeholder: FL("服务器地址，例如 http://nas.local:8096"), text: $address.value, symbol: "network")
            FlayerTextField(placeholder: FL("用户名"), text: $userName.value, symbol: "person")
            FlayerTextField(placeholder: FL("密码"), text: $password.value, symbol: "key", secure: true, onSubmit: submit)
            Text(FL("自动识别 Jellyfin 或 Emby。登录后访问令牌只保存在钥匙串中，密码不会被保存；播放时请求原始文件直接播放，不限制码率与分辨率。"))
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let error = state.error { FlayerFormMessage(text: error) }
            HStack {
                Spacer()
                if state.loading { ProgressView().controlSize(.small) }
                FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true) { state.form = nil }
                FlayerPillButton(title: FL("登录"), style: .prominent,
                                 isEnabled: !address.value.isEmpty && !userName.value.isEmpty && !state.loading, action: submit)
            }
        }
    }

    private func submit() {
        guard !address.value.isEmpty, !userName.value.isEmpty, !state.loading else { return }
        let secret = password.value
        // The password lives only for the sign-in request.
        password.value = ""
        let address = self.address.value, user = userName.value
        let store = self.store
        state.submitServer(address: address, userName: user, password: secret,
                           isSaved: { account in store.value.mediaServers.contains { $0.keychainAccount == account.keychainAccount } },
                           save: { account in
                               store.value.mediaServers.removeAll { $0.keychainAccount == account.keychainAccount }
                               store.value.mediaServers.append(account)
                           })
    }
}

struct NASAddWebDAVForm: View {
    @ObservedObject var state: NASBrowserState
    let store: FlayerPreferencesStore
    let draft: NASBrowserState.WebDAVDraft
    var showsTitle = true
    @StateObject private var name: FlayerLocal<String>
    @StateObject private var address: FlayerLocal<String>
    @StateObject private var userName = FlayerLocal("")
    @StateObject private var password = FlayerLocal("")
    /// The offline-prefetch grant switch (spec 4.1): off unless the person turns it on.
    @StateObject private var allowsOffline: FlayerLocal<Bool>

    init(state: NASBrowserState, store: FlayerPreferencesStore, draft: NASBrowserState.WebDAVDraft, showsTitle: Bool = true) {
        self.state = state; self.store = store; self.draft = draft; self.showsTitle = showsTitle
        _name = StateObject(wrappedValue: FlayerLocal(draft.name))
        _address = StateObject(wrappedValue: FlayerLocal(draft.address))
        _allowsOffline = StateObject(wrappedValue: FlayerLocal(draft.allowsOffline))
    }

    private var offlineState: OfflineGrantRules.FormState {
        OfflineGrantRules.formState(offlineOn: store.value.allowsLocal(.offlinePrefetch), isPikPak: draft.isPikPak,
                                    address: address.value, userName: userName.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if showsTitle { Text(draft.isPikPak ? "PikPak" : FL("添加 WebDAV 服务器")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary) }
            if !draft.isPikPak { FlayerTextField(placeholder: FL("显示名称（可选）"), text: $name.value, symbol: "tag") }
            FlayerTextField(placeholder: FL("服务器地址，例如 https://dav.example.com/dav"), text: $address.value, symbol: "network")
            FlayerTextField(placeholder: draft.isPikPak ? FL("WebDAV 用户名") : FL("用户名（匿名服务器留空）"), text: $userName.value, symbol: "person")
            FlayerTextField(placeholder: draft.isPikPak ? FL("WebDAV 密码") : FL("密码"), text: $password.value, symbol: "key", secure: true, onSubmit: submit)
            offlineGrantRow
            Text(draft.isPikPak
                 ? FL("用户名和密码是在 PikPak → WebDAV → 添加客户端 里为 Flayer 单独创建的，不是账号密码。PikPak 可能只对会员开放 WebDAV；地址必须使用 https。")
                 : FL("AList / OpenList、rclone serve webdav、pCloud、Yandex 和坚果云等 WebDAV 服务都可以。密码只保存在钥匙串中；公网地址必须使用 https。"))
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let error = state.error { FlayerFormMessage(text: error) }
            HStack {
                Spacer()
                if state.loading { ProgressView().controlSize(.small) }
                FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true) { state.form = nil }
                FlayerPillButton(title: FL("登录"), style: .prominent, isEnabled: !address.value.isEmpty && !state.loading, action: submit)
            }
        }
    }

    /// The grant switch and what it says (spec 4.1): there only while offline prefetch is on, never for PikPak; disabled and off with its reason
    /// when the address cannot be exported from.
    @ViewBuilder private var offlineGrantRow: some View {
        let offline = offlineState
        if offline != .absent {
            let usable = offline == .available
            let title = FL("允许把整个文件存到本机（离线预取）")
            if usable {
                FlayerToggleRow(title: title, isOn: $allowsOffline.value)
            } else {
                // Only the switch is unavailable. Keep its explanation readable, including under Increase Contrast.
                HStack(spacing: FlayerSpace.md) {
                    FlayerShortText(text: title, style: .body)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(true)
                    Spacer(minLength: FlayerSpace.sm)
                    Toggle(title, isOn: .constant(false))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .disabled(true).accessibilityLabel(title)
                }
                .padding(.vertical, FlayerSpace.xs)
            }
            Text(usable ? FL("只在你为某部剧打开离线预取后才会下载。只用于你自己的服务器。") : FL("离线预取需要 https 地址。"))
                .flayerFont(.cardCaption).foregroundStyle(usable ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.warningText))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func submit() {
        guard !address.value.isEmpty, !state.loading else { return }
        // The typed password stays in the form until the server accepts it (success closes the form).
        let store = self.store, state = self.state
        let wantsGrant = OfflineGrantRules.formWantsGrant(isOn: allowsOffline.value, state: offlineState)
        state.submitWebDAV(name: name.value, address: address.value, userName: userName.value, password: password.value,
                           save: { server in
            store.value.webDAVServers.append(server)
            // The server stays when the grant cannot be written; the person is told on the player window.
            guard wantsGrant else { return }
            do { try store.setOfflineExportPermission(.clearPersonalFileExport, for: server) }
            catch { state.notify(FL("无法保存离线预取设置：\(verbatim: OfflineGrantRules.reason(error))")) }
        })
    }
}

struct NASAddShareForm: View {
    @ObservedObject var state: NASBrowserState
    let store: FlayerPreferencesStore
    var showsTitle = true
    @StateObject private var address = FlayerLocal("")
    @StateObject private var name = FlayerLocal("")
    @StateObject private var guest = FlayerLocal(false)

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if showsTitle { Text(FL("添加 SMB 共享")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary) }
            FlayerTextField(placeholder: FL("共享地址，例如 smb://nas.local/影片"), text: $address.value, symbol: "network", onSubmit: submit)
            FlayerTextField(placeholder: FL("显示名称（可选）"), text: $name.value, symbol: "tag")
            FlayerToggleRow(title: FL("以访客身份连接"), isOn: $guest.value)
            Text(FL("连接时由 macOS 询问用户名和密码，可选择存入你的钥匙串；Flayer 不保存 SMB 密码，地址中也不要填写密码。"))
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let error = state.error { FlayerFormMessage(text: error) }
            HStack {
                Spacer()
                FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true) { state.form = nil }
                FlayerPillButton(title: FL("连接"), style: .prominent, isEnabled: !address.value.isEmpty, action: submit)
            }
        }
    }

    private func submit() {
        guard let share = state.makeShare(address: address.value, name: name.value, guest: guest.value) else { return }
        store.value.smbShares.removeAll { $0.url == share.url }
        store.value.smbShares.append(share)
        state.connect(share)
    }
}

// MARK: - Settings

/// 网络 › NAS 与媒体服务器: signed-in servers, saved shares and progress sync.
struct NASSettingsSection: View {
    @Bindable private var store: FlayerPreferencesStore
    @StateObject private var status = FlayerLocal<String?>(nil)
    /// The reason an offline-prefetch switch could not be saved, per server (spec 4.2).
    @StateObject private var offlineErrors = FlayerLocal<[UUID: String]>([:])
    /// The drives the app has registered, as (id, name); tests and snapshots pass their own.
    var registeredDrives: () -> [(id: String, title: String)]

    @MainActor init(store: FlayerPreferencesStore? = nil,
                    registeredDrives: @escaping () -> [(id: String, title: String)] = {
                        RemoteDriveRegistry.live.providers.filter { $0.availability != .hidden }.map { (id: $0.id, title: $0.displayName) }
                    }) {
        self._store = Bindable(wrappedValue: store ?? .shared)
        self.registeredDrives = registeredDrives
    }

    private var frameRows: [DriveFrameReadingRows.Row] {
        DriveFrameReadingRows.make(providers: registeredDrives(), servers: store.value.webDAVServers)
    }

    var body: some View {
        Section(FL("NAS 与媒体服务器")) {
            if store.value.mediaServers.isEmpty, store.value.smbShares.isEmpty, store.value.webDAVServers.isEmpty {
                SettingsNote(text: FL("还没有添加媒体服务器或 SMB 共享。在“文件 › NAS 与媒体库…”中添加。"))
            }
            ForEach(store.value.mediaServers) { account in
                HStack {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(account.name).roomFormTitle()
                        Text("\(account.kind.displayName) · \(account.userName) · \(account.baseURL.host ?? "")").settingsCaption()
                    }
                    Spacer()
                    Button(FL("退出登录")) { logout(account) }
                }
            }
            ForEach(store.value.smbShares) { share in
                HStack {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(share.name).roomFormTitle()
                        Text(verbatim: share.url.absoluteString).settingsCaption()
                    }
                    Spacer()
                    SettingsButton(FL("移除")) { store.value.smbShares.removeAll { $0.id == share.id } }
                }
            }
            ForEach(store.value.webDAVServers) { server in
                HStack {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(server.name).roomFormTitle().flayerLayoutProbe("nas.webdav.parent.\(server.id)")
                        Text(verbatim: server.baseURL.absoluteString).settingsCaption()
                    }
                    Spacer()
                    SettingsButton(FL("移除")) { removeWebDAV(server) }
                }
                offlineRow(server)
            }
            ForEach(frameRows) { row in
                Toggle(FL("读取 \(verbatim: row.title) 的视频画面"),
                       isOn: Binding(get: { store.value.readsDriveFrames(driveID: row.id) }, set: { store.value.setReadsDriveFrames($0, driveID: row.id) }))
            }
            if !frameRows.isEmpty {
                SettingsNote(text: FL("仅用于“NAS 与媒体库”中的网盘文件夹：为每个视频读取一帧画面，每个视频最多读取 12 MB，按流量计费的网络上不读取。浏览时读取的画面保存在应用缓存中，最多保留 30 天（上限 200 MB）；关闭播放历史时不保存；清除播放历史或已下载的海报时会一并删除。"))
            }
            Toggle(FL("向媒体服务器同步播放进度"), isOn: $store.value.mediaServerReportProgress)
            if let text = status.value { SettingsNote(text: text) }
            SettingsNote(text: FL("Jellyfin / Emby 的访问令牌和 WebDAV 密码只保存在钥匙串中，播放时只通过请求头发送；SMB 密码由 macOS 管理，Flayer 不保存。"))
        }
    }

    /// 离线预取 under a saved server (spec 4.2): a switch for the grant, its caption, and the reason when saving failed. Absent while offline
    /// prefetch is off and for PikPak; disabled and off, with the https note, when the address cannot be exported from.
    @ViewBuilder private func offlineRow(_ server: FlayerWebDAVServer) -> some View {
        let granted = store.offlineExportPermission(for: server) == .clearPersonalFileExport
        switch OfflineGrantRules.rowState(offlineOn: store.value.allowsLocal(.offlinePrefetch), server: server, isGranted: granted) {
        case .absent:
            EmptyView()
        case .switchRow(let isOn):
            VodSettingsIndent {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    Toggle(isOn: Binding(get: { isOn }, set: { setOfflineGrant($0, for: server) })) {
                        Text(FL("离线预取")).flayerLayoutProbe("nas.webdav.offline.\(server.id)")
                        Text(FL("关闭后不再存新的集，已存到本机的不会删除。")).settingsCaption()
                    }
                    if let message = offlineErrors.value[server.id] {
                        Text(message).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .needsHTTPS:
            VodSettingsIndent {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    Toggle(FL("离线预取"), isOn: .constant(false)).disabled(true)
                    Text(FL("离线预取需要 https 地址。")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func setOfflineGrant(_ on: Bool, for server: FlayerWebDAVServer) {
        do {
            try store.setOfflineExportPermission(on ? .clearPersonalFileExport : .playbackOnly, for: server)
            offlineErrors.value[server.id] = nil
        } catch {
            offlineErrors.value[server.id] = FL("无法保存离线预取设置：\(verbatim: OfflineGrantRules.reason(error))")
        }
    }

    /// The server and its Keychain password go together.
    private func removeWebDAV(_ server: FlayerWebDAVServer) {
        guard !FlayerUITestEnvironment.requested else { store.value.webDAVServers.removeAll { $0.id == server.id }; return }
        do { try FlayerWebDAVServer.remove(server, from: &store.value.webDAVServers) }
        catch { status.value = FL("无法从钥匙串删除登录凭据，服务器已保留") }
    }

    private func logout(_ account: MediaServerAccount) {
        store.value.mediaServers.removeAll { $0.id == account.id }
        guard !FlayerUITestEnvironment.requested else { status.value = FL("GUI 隔离验收不移除真实服务凭据"); return }
        let client = MediaServerClient(account: account, deviceID: store.mediaServerDeviceID())
        Task {
            do { try await client.logout(); status.value = FL("已退出 \(account.name)，钥匙串中的令牌已删除") }
            catch { status.value = FL("退出登录失败：\((error as? FlayerError)?.message ?? error.localizedDescription)") }
        }
    }
}
