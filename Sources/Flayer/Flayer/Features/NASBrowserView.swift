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
    /// The remote drives (QuarkFS, PikPak); tests pass fakes.
    var drives: () -> [any RemoteDriveProvider] = { [] }
    var openApplication: (String) -> Void = { _ in }
    /// One PROPFIND with the given credentials; throws when the server refuses them.
    var verifyWebDAV: (URL, String, String) async throws -> Void = { _, _, _ in }
    var storeWebDAVPassword: (FlayerWebDAVServer, String) throws -> Void = { _, _ in }
    var savedWebDAVServers: () -> [FlayerWebDAVServer] = { [] }

    static func live(session: FlayerSession) -> NASBrowserEnvironment {
        NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: session.controller.playlist,
            open: { [weak session] in session?.open($0) },
            openItem: { [weak session] item, client in session?.openMediaServerItem(item, client: client) },
            loadSubtitle: { [weak session] url in
                guard let session, session.hasMedia else { return }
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
            savedWebDAVServers: { FlayerPreferencesStore.shared.value.webDAVServers })
    }
}

/// Browsing state of the NAS sheet (the @State macro is unavailable under CLT).
@MainActor
final class NASBrowserState: ObservableObject {
    enum Place: Hashable { case volume(URL), share(UUID), server(UUID), drive(String) }
    enum Target: Hashable { case folder(URL), library(String?), remote(RemoteDriveFolder) }
    struct DriveRow: Identifiable, Equatable { let id: String; let title: String; let availability: RemoteDriveAvailability }
    struct Crumb: Hashable { let title: String; let target: Target }
    enum Form { case server, share, webdav }
    struct WebDAVDraft: Hashable { var name: String; var address: String; var isPikPak: Bool }

    @Published var selection: Place?
    @Published var path: [Crumb] = []
    @Published private(set) var files: [NetworkShareEntry] = []
    @Published private(set) var items: [MediaServerItem] = []
    @Published private(set) var resume: [MediaServerItem] = []
    @Published private(set) var totalItems = 0
    @Published private(set) var loading = false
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

    private let environment: NASBrowserEnvironment
    private(set) var client: MediaServerClient?
    private var task: Task<Void, Never>?
    private var signIn: Task<Void, Never>?
    /// Decoded posters at tile size, bounded by bytes (least recently used out first). Views read a poster through `poster(for:)`
    /// into their own state, so a poster arriving redraws one tile and never the grid.
    let posterCache = PosterImageCache(byteLimit: NASBrowserState.posterByteLimit)
    private var posterRequests: [String: Task<NSImage?, Never>] = [:]
    nonisolated static let posterByteLimit = 48 * 1024 * 1024
    /// The pixel width a tile is decoded at (2x the tile).
    nonisolated static let posterPixelWidth = 264
    private(set) var mountedShares: [UUID: URL] = [:]

    init(environment: NASBrowserEnvironment) { self.environment = environment }

    deinit { task?.cancel(); signIn?.cancel() }

    func refreshVolumes() { volumes = NetworkShareBrowser.mountedNetworkVolumes() }

    /// Offscreen snapshots only: puts the browser into a state without a network, a mounted volume or a server.
    func seedForSnapshot(selection: Place?, path: [Crumb] = [], files: [NetworkShareEntry] = [], items: [MediaServerItem] = [],
                         resume: [MediaServerItem] = [], totalItems: Int = 0, posters: [String: NSImage] = [:],
                         driveRows: [DriveRow] = [], volumes: [URL] = [], footnote: String? = nil, error: String? = nil, form: Form? = nil) {
        self.selection = selection; self.path = path; self.files = files; self.items = items; self.resume = resume
        self.totalItems = totalItems; self.driveRows = driveRows; self.volumes = volumes
        self.footnote = footnote; self.error = error; self.form = form
        for (id, image) in posters {
            posterCache.insert(image, cost: Int(image.size.width * image.size.height * 4), for: Self.posterKey(id))
        }
    }

    private static func posterKey(_ itemID: String) -> PosterImageKey {
        PosterImageKey(path: "mediaserver/\(itemID)", pixelWidth: posterPixelWidth)
    }

    // MARK: Remote drives

    func refreshDrives() {
        driveRows = environment.drives().map { DriveRow(id: $0.id, title: $0.displayName, availability: $0.availability) }
            .filter { $0.availability != .hidden }
        // The drive that is open was removed (a server removed in settings while the sheet is open).
        if case .drive(let id)? = selection, !driveRows.contains(where: { $0.id == id }) { begin(nil) }
    }

    private func drive(_ id: String) -> (any RemoteDriveProvider)? { environment.drives().first { $0.id == id } }

    func selectDrive(_ id: String) {
        guard let provider = drive(id) else { return }
        begin(.drive(id))
        footnote = provider.footnote
        switch provider.availability {
        case .hidden: break
        case .needsAttention(let issue): driveIssue = issue
        case .ready:
            path = [Crumb(title: provider.displayName, target: .remote(provider.rootFolder))]
            loadRemote(provider, provider.rootFolder)
        }
    }

    // MARK: WebDAV servers

    static let pikPakDraft = WebDAVDraft(name: "PikPak", address: FlayerWebDAVServer.pikPakAddress, isPikPak: true)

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
        if path.isEmpty, case .drive(let id)? = selection { selectDrive(id) } else { reload() }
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
        loading = true; error = nil; driveIssue = nil; files = []
        driveNote = provider.preparingNote
        task = Task { [weak self] in
            do {
                let entries = try await provider.list(folder)
                guard let self, !Task.isCancelled else { return }
                self.files = entries; self.loading = false; self.driveNote = nil
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false; self.driveNote = nil
                self.driveIssue = (error as? FlayerError).flatMap { provider.issue(for: $0) }
                self.error = self.driveIssue?.message ?? Self.message(error)
            }
        }
    }

    /// The listed siblings become the queue (each through the provider) and the chosen file opens.
    private func playRemote(_ entry: NetworkShareEntry, provider: any RemoteDriveProvider) {
        let siblings = files.filter { $0.kind == .media && !PlaylistStore.isPlaylistFile($0.url) }
        guard PlaylistStore.isPlaylistFile(entry.url) == false else { return }
        task?.cancel()
        loading = true; error = nil
        let place = selection
        task = Task { [weak self] in
            do {
                let chosen = try await provider.playbackSource(for: entry)
                var queue: [MediaSource] = []
                for sibling in siblings { queue.append(sibling.url == entry.url ? chosen : try await provider.playbackSource(for: sibling)) }
                guard let self, !Task.isCancelled, self.selection == place else { return }
                if !queue.isEmpty {
                    self.environment.playlist.load(sources: queue)
                    if let index = queue.firstIndex(where: { $0.url == chosen.url }) { self.environment.playlist.setCurrent(queue[index]) }
                }
                self.loading = false
                self.environment.open(.init(source: .url(chosen.url)))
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
        begin(.share(share.id))
        loading = true
        let mounter = environment.mounter
        task = Task { [weak self] in
            do {
                let mount = try await mounter.mount(share.url, guest: share.guest)
                guard let self, !Task.isCancelled else { return }
                self.mountedShares[share.id] = mount
                var folder = mount
                for component in share.url.pathComponents.filter({ $0 != "/" }).dropFirst() { folder.appendPathComponent(component, isDirectory: true) }
                if !FileManager.default.fileExists(atPath: folder.path) { folder = mount }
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
        guard let mount = mountedShares.removeValue(forKey: share.id) else { return }
        if selection == .share(share.id) { begin(nil) }
        let mounter = environment.mounter
        Task { [weak self] in
            do { try await mounter.unmount(mount) } catch { self?.error = Self.message(error) }
            self?.refreshVolumes()
        }
    }

    func activate(_ entry: NetworkShareEntry) {
        if case .drive(let id)? = selection {
            guard let provider = drive(id) else { begin(nil); return }
            switch entry.kind {
            case .folder:
                let folder = RemoteDriveFolder(url: entry.url, itemID: entry.itemID)
                path.append(Crumb(title: entry.name, target: .remote(folder)))
                loadRemote(provider, folder)
            case .media: playRemote(entry, provider: provider)
            case .subtitle: loadRemoteSubtitle(entry, provider: provider)
            }
            return
        }
        // Rows of a share or volume are file URLs; anything else is a stale row of a drive that is gone.
        guard entry.url.isFileURL else { return }
        switch entry.kind {
        case .folder:
            path.append(Crumb(title: entry.name, target: .folder(entry.url)))
            loadFolder(entry.url)
        case .media: play(entry)
        case .subtitle: environment.loadSubtitle(entry.url)
        }
    }

    /// The listed siblings become the queue and the chosen file opens as itself, so
    /// the coordinator does not rescan the share folder on the main actor. A playlist
    /// file opens as it does from Finder: parsed into the queue (a .cue sheet stays media).
    func play(_ entry: NetworkShareEntry) {
        if PlaylistStore.isPlaylistFile(entry.url) {
            environment.open(FlayerExternalOpenService.request(forLocal: [entry.url]))
        } else {
            let siblings = files.filter { $0.kind == .media && !PlaylistStore.isPlaylistFile($0.url) }.map { MediaSource(url: $0.url) }
            if !siblings.isEmpty { environment.playlist.load(sources: siblings) }
            environment.open(.init(source: .url(entry.url)))
        }
        environment.dismiss()
    }

    private func loadFolder(_ folder: URL) {
        task?.cancel()
        loading = true; error = nil; files = []
        task = Task { [weak self] in
            do {
                let entries = try await NetworkShareBrowser.list(folder)
                guard let self, !Task.isCancelled else { return }
                self.files = entries; self.loading = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = false; self.error = Self.message(error)
            }
        }
    }

    // MARK: Jellyfin / Emby

    func selectServer(_ account: MediaServerAccount) {
        begin(.server(account.id))
        client = environment.makeClient(account)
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
            let data = try? await client.image(itemID: item.id, tag: tag, width: 320)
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

    // MARK: Navigation

    func navigate(to index: Int) {
        guard path.indices.contains(index), index < path.count - 1 else { return }
        path = Array(path.prefix(index + 1))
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
        selection = place; form = nil; error = nil; loading = false
        files = []; items = []; resume = []; totalItems = 0; path = []
        client = nil; posterCache.removeAll(); posterRequests.values.forEach { $0.cancel() }; posterRequests = [:]
        driveIssue = nil; footnote = nil; driveNote = nil
    }

    static func message(_ error: Error) -> String {
        (error as? FlayerError)?.message ?? FL("操作失败，请重试")
    }
}

// MARK: - View

struct NASBrowserView: View {
    let session: FlayerSession
    @StateObject private var state: NASBrowserState
    @Bindable private var store = FlayerPreferencesStore.shared
    @Environment(\.flayerTextScale) private var textScale

    init(session: FlayerSession, environment: NASBrowserEnvironment? = nil, state: NASBrowserState? = nil) {
        self.session = session
        let browsing = state ?? NASBrowserState(environment: environment ?? .live(session: session))
        _state = StateObject(wrappedValue: browsing)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: "server.rack").font(.flayerGlyph(FlayerMetrics.driveHeaderGlyph, weight: .semibold)).foregroundStyle(FlayerPalette.accent)
                    .accessibilityHidden(true)
                Text(FL("NAS 与媒体库")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.rowButton) { session.ui.overlay = .none }
            }
            .padding(.horizontal, FlayerSpace.lg)
            .frame(height: FlayerMetrics.topBarHeight)
            Divider().overlay(FlayerPalette.hairline)
            if FlayerUITestEnvironment.requested && !FlayerSnapshotMode.isActive {
                FlayerEmptyState(symbol: "server.rack", title: FL("GUI 隔离验收不连接网络共享或媒体服务器"),
                                 message: FL("此环境不访问局域网、钥匙串或已挂载的网络卷。"))
                    .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    sidebar.frame(width: sidebarWidth)
                    Divider().overlay(FlayerPalette.hairline)
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(width: FlayerMetrics.driveBrowserWidth, height: FlayerMetrics.driveBrowserHeight)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.panel)
        .onAppear { if !FlayerUITestEnvironment.requested { state.refreshVolumes(); state.refreshDrives() } }
        .onChange(of: store.value.webDAVServers) { _, _ in state.refreshDrives() }
        // Closing the sheet abandons a sign-in that is still running.
        .onDisappear { state.cancelSignIn() }
    }

    // MARK: Sidebar

    /// The entries the interface itself puts in the sidebar (the user's own names are cut at the end by their rows).
    private var sidebarTitles: [String] { [FL("添加共享…"), FL("添加 WebDAV…"), FL("添加服务器…")] }

    /// As wide as its widest entry in the language in use, between today's 220 and 280 (G6). The note of an empty group is counted too: it
    /// is one line where the width allows, so that a CJK note is not broken in the middle of a word.
    var sidebarWidth: CGFloat {
        Self.sidebarWidth(titles: sidebarTitles, note: FL("没有已挂载的网络卷"), textScale: textScale)
    }

    static func sidebarWidth(titles: [String], note: String, textScale: CGFloat) -> CGFloat {
        let rows = FlayerSidebarSizing.width(titles: titles, minimum: FlayerMetrics.driveSidebarWidth, maximum: FlayerFit.SidebarMaximum.drives,
                                             outerPadding: FlayerSpace.sm, textScale: textScale)
        let noteWidth = FlayerFit.textWidth(note, font: FlayerFit.nsFont(.cardCaption, scale: textScale)) + FlayerSpace.sm * 2 + FlayerSpace.control * 2 + 2
        return min(max(rows, ceil(noteWidth)), FlayerFit.SidebarMaximum.drives)
    }

    /// The add forms' column: today's 420, wider when a placeholder of the language in use needs it, at most 520 and never wider than the
    /// pane (G5: a placeholder that still does not fit is cut at its end).
    private var formColumnWidth: CGFloat {
        let placeholders = [FL("服务器地址，例如 https://dav.example.com/dav"), FL("用户名（匿名服务器留空）"), FL("服务器地址，例如 http://nas.local:8096"),
                            FL("共享地址，例如 smb://nas.local/影片"), FL("WebDAV 用户名")]
        return Self.formColumnWidth(placeholders: placeholders, sidebarWidth: sidebarWidth, textScale: textScale)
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

    /// A sidebar group label: one line, then the type at 0.85, then two lines (G6). Looks like `FlayerSectionHeader`'s group label.
    private func sidebarHeader(_ title: String) -> some View {
        FlayerFitLabel(text: title, style: .groupLabel)
            .foregroundStyle(FlayerPalette.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, FlayerMetrics.groupLabelTop)
            .padding(.bottom, FlayerMetrics.groupLabelBottom)
    }

    private var sidebar: some View {
        FlayerScrollView {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                sidebarHeader(FL("已挂载网络卷"))
                if state.volumes.isEmpty {
                    Text(FL("没有已挂载的网络卷")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, FlayerSpace.control).padding(.bottom, FlayerSpace.xs)
                }
                ForEach(state.volumes, id: \.self) { volume in
                    FlayerSidebarRow(symbol: "externaldrive.connected.to.line.below", title: volume.lastPathComponent,
                                     isSelected: state.selection == .volume(volume)) { state.selectVolume(volume) }
                }
                sidebarHeader(FL("SMB 共享"))
                ForEach(store.value.smbShares) { share in
                    FlayerRow(title: share.name, subtitle: share.url.host, symbol: "server.rack",
                              isSelected: state.selection == .share(share.id)) { state.connect(share) } accessory: {
                        if state.mountedShares[share.id] != nil {
                            Button { state.disconnect(share) } label: {
                                Image(systemName: "eject").foregroundStyle(FlayerPalette.textTertiary)
                            }
                            .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled().help(FL("断开")).accessibilityLabel(FL("断开"))
                        }
                    }
                }
                FlayerWrapRow(title: FL("添加共享…"), symbol: "plus.circle", isSelected: state.form == .share) { state.form = .share }
                sidebarHeader(FL("网盘"))
                ForEach(state.driveRows) { row in
                    FlayerSidebarRow(symbol: "externaldrive.badge.icloud", title: row.title,
                                     isSelected: state.selection == .drive(row.id)) { state.selectDrive(row.id) }
                }
                if !store.value.webDAVServers.contains(where: \.isPikPak) {
                    FlayerSidebarRow(symbol: "externaldrive.badge.icloud", title: "PikPak", isSelected: state.form == .webdav && state.webDAVDraft.isPikPak) {
                        state.openWebDAVForm(pikPak: true)
                    }
                }
                FlayerWrapRow(title: FL("添加 WebDAV…"), symbol: "plus.circle", isSelected: state.form == .webdav && !state.webDAVDraft.isPikPak) {
                    state.openWebDAVForm()
                }
                sidebarHeader("Jellyfin · Emby")
                ForEach(store.value.mediaServers) { account in
                    FlayerRow(title: account.name, subtitle: "\(account.kind.displayName) · \(account.userName)", symbol: "play.tv",
                              isSelected: state.selection == .server(account.id)) { state.selectServer(account) }
                }
                FlayerWrapRow(title: FL("添加服务器…"), symbol: "plus.circle", isSelected: state.form == .server) { state.form = .server }
            }
            .padding(.horizontal, FlayerSpace.sm).padding(.bottom, FlayerSpace.sm)
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let form = state.form {
            FlayerCenteredColumn(maxWidth: formColumnWidth) {
                switch form {
                case .server: NASAddServerForm(state: state, store: store)
                case .share: NASAddShareForm(state: state, store: store)
                case .webdav: NASAddWebDAVForm(state: state, store: store, draft: state.webDAVDraft).id(state.webDAVDraft)
                }
            }
        } else if state.selection == nil {
            NASEmptyChoice(addServer: { state.form = .server }, addShare: { state.form = .share })
        } else {
            VStack(alignment: .leading, spacing: 0) {
                breadcrumb
                Divider().overlay(FlayerPalette.hairline)
                if let error = state.driveIssue?.message ?? state.error {
                    HStack(spacing: FlayerSpace.gap) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                        Text(error).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        if let action = state.driveIssue?.action {
                            FlayerPillButton(title: action.title, style: .secondary, size: .compact) { state.runDriveIssueAction() }
                        }
                        if state.driveIssue?.openApplicationBundleID != nil {
                            FlayerPillButton(title: FL("打开应用"), style: .secondary, size: .compact) { state.openDriveApplication() }
                        }
                        FlayerPillButton(title: FL("重试"), style: .secondary, size: .compact) { state.retry() }
                    }
                    .padding(.vertical, FlayerMetrics.noticePaddingVertical).padding(.horizontal, FlayerMetrics.noticePaddingHorizontal)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
                    .padding(.horizontal, FlayerSpace.md).padding(.top, FlayerSpace.sm)
                }
                if let note = state.driveNote {
                    HStack(spacing: FlayerSpace.gap) { ProgressView().controlSize(.small); Text(note).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary) }
                        .padding(.horizontal, FlayerSpace.md).padding(.vertical, FlayerSpace.sm)
                }
                if case .library = state.path.last?.target { libraryGrid } else { fileList }
                if let note = state.footnote, !state.path.isEmpty {
                    Text(note).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .padding(.horizontal, FlayerSpace.md).padding(.vertical, FlayerSpace.gap)
                }
            }
        }
    }

    private var breadcrumb: some View {
        HStack(spacing: FlayerSpace.xs) {
            FlayerScrollView(.horizontal) {
                HStack(spacing: FlayerSpace.xs) {
                    ForEach(Array(state.path.enumerated()), id: \.offset) { index, crumb in
                        if index > 0 { Image(systemName: "chevron.right").font(.flayerGlyph(FlayerMetrics.minimumTextSize, weight: .semibold)).foregroundStyle(FlayerPalette.textTertiary) }
                        Button { state.navigate(to: index) } label: {
                            Text(crumb.title).flayerFont(.cardTitle)
                                .foregroundStyle(index == state.path.count - 1 ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                    }
                }
            }
            if state.loading { ProgressView().controlSize(.small) }
            FlayerIconButton(symbol: "arrow.clockwise", label: FL("刷新"), size: FlayerMetrics.rowButton) { state.reload() }
        }
        .padding(.horizontal, FlayerSpace.md)
        .frame(height: FlayerMetrics.browserBarHeight)
    }

    private var fileList: some View {
        FlayerScrollView {
            LazyVStack(spacing: FlayerSpace.xxs) {
                ForEach(state.files) { entry in
                    FlayerRow(title: entry.name, subtitle: subtitle(for: entry), symbol: symbol(for: entry),
                              isDimmed: entry.kind == .subtitle) { state.activate(entry) }
                        .secondarySubtitle()
                }
                if state.files.isEmpty, !state.loading, state.error == nil {
                    FlayerEmptyState(symbol: "folder", title: FL("这个文件夹里没有媒体文件"))
                }
            }
            .padding(FlayerSpace.sm)
        }
    }

    private var posterColumns: [GridItem] {
        [GridItem(.adaptive(minimum: FlayerMetrics.posterWidth, maximum: FlayerMetrics.posterWidth), spacing: FlayerSpace.md, alignment: .top)]
    }

    private var libraryGrid: some View {
        FlayerScrollView {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                if !state.resume.isEmpty {
                    FlayerSectionHeader(title: FL("继续观看"))
                    // 继续观看 wraps into the same grid as the library: a plain wheel scrolls the page, there is no horizontal row.
                    LazyVGrid(columns: posterColumns, alignment: .leading, spacing: FlayerSpace.lg) {
                        ForEach(state.resume) { item in NASPosterCard(item: item, state: state) }
                    }
                    FlayerSectionHeader(title: FL("媒体库"))
                }
                LazyVGrid(columns: posterColumns,
                          alignment: .leading, spacing: FlayerSpace.lg) {
                    ForEach(state.items) { item in NASPosterCard(item: item, state: state) }
                }
                if state.items.count < state.totalItems {
                    HStack { Spacer(); FlayerPillButton(title: FL("加载更多"), style: .secondary, isEnabled: !state.loading) { state.loadMore() }; Spacer() }
                }
                if state.items.isEmpty, !state.loading, state.error == nil {
                    FlayerEmptyState(symbol: "film.stack", title: FL("这里没有内容"))
                }
            }
            .padding(.horizontal, FlayerSpace.md).padding(.bottom, FlayerSpace.md)
        }
    }

    private func symbol(for entry: NetworkShareEntry) -> String {
        switch entry.kind {
        case .folder: return "folder"
        case .media: return PlaylistStore.isAudioFile(entry.url) ? "music.note" : "film"
        case .subtitle: return "captions.bubble"
        }
    }

    private func subtitle(for entry: NetworkShareEntry) -> String? {
        guard entry.kind != .folder else { return nil }
        return entry.size.map { FlayerFileFacts.size($0) }
    }
}

/// A library item as a poster tile: 2:3 for the library and for 继续观看 alike, with its watched progress on the bottom edge.
private struct NASPosterCard: View {
    let item: MediaServerItem
    let state: NASBrowserState
    /// The one observable state of this tile: its poster.
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)

    var body: some View {
        FlayerPosterTile(title: item.displayTitle, caption: item.productionYear.map { String($0) }, image: poster.value,
                         progress: progress, placeholderSymbol: item.isFolder ? "folder" : "film") { state.activate(item) }
            .frame(width: FlayerMetrics.posterWidth)
            .task(id: item.id) { poster.value = await state.poster(for: item) }
    }

    private var progress: Double? {
        guard let resume = item.resumeSeconds, let total = item.runTimeSeconds, total > 0 else { return nil }
        return min(1, resume / total)
    }
}

/// The right pane before anything is chosen: the composed empty block with the two ways to add a source.
private struct NASEmptyChoice: View {
    let addServer: () -> Void
    let addShare: () -> Void

    var body: some View {
        FlayerEmptyState(symbol: "server.rack", title: FL("选择网络卷、SMB 共享或媒体服务器"),
                         message: FL("SMB 由 macOS 挂载，密码由系统管理；Jellyfin / Emby 请求服务器提供原始文件直接播放。"),
                         actionTitle: FL("添加服务器…"), action: addServer,
                         scale: .adaptive, secondActionTitle: FL("添加共享…"), secondAction: addShare)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NASAddServerForm: View {
    @ObservedObject var state: NASBrowserState
    let store: FlayerPreferencesStore
    @StateObject private var address = FlayerLocal("")
    @StateObject private var userName = FlayerLocal("")
    @StateObject private var password = FlayerLocal("")

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Text(FL("添加 Jellyfin / Emby 服务器")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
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

private struct NASAddWebDAVForm: View {
    @ObservedObject var state: NASBrowserState
    let store: FlayerPreferencesStore
    let draft: NASBrowserState.WebDAVDraft
    @StateObject private var name: FlayerLocal<String>
    @StateObject private var address: FlayerLocal<String>
    @StateObject private var userName = FlayerLocal("")
    @StateObject private var password = FlayerLocal("")

    init(state: NASBrowserState, store: FlayerPreferencesStore, draft: NASBrowserState.WebDAVDraft) {
        self.state = state; self.store = store; self.draft = draft
        _name = StateObject(wrappedValue: FlayerLocal(draft.name))
        _address = StateObject(wrappedValue: FlayerLocal(draft.address))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Text(draft.isPikPak ? "PikPak" : FL("添加 WebDAV 服务器")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
            if !draft.isPikPak { FlayerTextField(placeholder: FL("显示名称（可选）"), text: $name.value, symbol: "tag") }
            FlayerTextField(placeholder: FL("服务器地址，例如 https://dav.example.com/dav"), text: $address.value, symbol: "network")
            FlayerTextField(placeholder: draft.isPikPak ? FL("WebDAV 用户名") : FL("用户名（匿名服务器留空）"), text: $userName.value, symbol: "person")
            FlayerTextField(placeholder: draft.isPikPak ? FL("WebDAV 密码") : FL("密码"), text: $password.value, symbol: "key", secure: true, onSubmit: submit)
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

    private func submit() {
        guard !address.value.isEmpty, !state.loading else { return }
        // The typed password stays in the form until the server accepts it (success closes the form).
        let store = self.store
        state.submitWebDAV(name: name.value, address: address.value, userName: userName.value, password: password.value,
                           save: { server in store.value.webDAVServers.append(server) })
    }
}

private struct NASAddShareForm: View {
    @ObservedObject var state: NASBrowserState
    let store: FlayerPreferencesStore
    @StateObject private var address = FlayerLocal("")
    @StateObject private var name = FlayerLocal("")
    @StateObject private var guest = FlayerLocal(false)

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            Text(FL("添加 SMB 共享")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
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
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var status = FlayerLocal<String?>(nil)

    var body: some View {
        Section(FL("NAS 与媒体服务器")) {
            if store.value.mediaServers.isEmpty, store.value.smbShares.isEmpty, store.value.webDAVServers.isEmpty {
                SettingsNote(text: FL("还没有添加媒体服务器或 SMB 共享。在“文件 › NAS 与媒体库…”中添加。"))
            }
            ForEach(store.value.mediaServers) { account in
                HStack {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(account.name)
                        Text("\(account.kind.displayName) · \(account.userName) · \(account.baseURL.host ?? "")").settingsCaption()
                    }
                    Spacer()
                    Button(FL("退出登录")) { logout(account) }
                }
            }
            ForEach(store.value.smbShares) { share in
                HStack {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(share.name)
                        Text(verbatim: share.url.absoluteString).settingsCaption()
                    }
                    Spacer()
                    Button(FL("移除")) { store.value.smbShares.removeAll { $0.id == share.id } }
                }
            }
            ForEach(store.value.webDAVServers) { server in
                HStack {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(server.name)
                        Text(verbatim: server.baseURL.absoluteString).settingsCaption()
                    }
                    Spacer()
                    Button(FL("移除")) { removeWebDAV(server) }
                }
            }
            Toggle(FL("向媒体服务器同步播放进度"), isOn: $store.value.mediaServerReportProgress)
            if let text = status.value { SettingsNote(text: text) }
            SettingsNote(text: FL("Jellyfin / Emby 的访问令牌和 WebDAV 密码只保存在钥匙串中，播放时只通过请求头发送；SMB 密码由 macOS 管理，Flayer 不保存。"))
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
