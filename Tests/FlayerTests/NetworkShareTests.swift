import AppKit
import Darwin
import Foundation
import Testing
@testable import Flayer

/// Returns a fixed folder as the "mount point" and records what was asked.
final class FakeShareMounter: NetworkShareMounting, @unchecked Sendable {
    private let lock = NSLock()
    private let mountPoint: URL
    private var calls: [(URL, Bool)] = []
    private var unmounted: [URL] = []
    init(mountPoint: URL) { self.mountPoint = mountPoint }
    func mount(_ url: URL, guest: Bool) async throws -> URL { lock.lock(); calls.append((url, guest)); lock.unlock(); return mountPoint }
    func unmount(_ volume: URL) async throws { lock.lock(); unmounted.append(volume); lock.unlock() }
    var mounts: [(URL, Bool)] { lock.lock(); defer { lock.unlock() }; return calls }
    var unmounts: [URL] { lock.lock(); defer { lock.unlock() }; return unmounted }
}

@Suite("SMB shares and NAS browser", .serialized)
struct NetworkShareTests {
    @Test func shareAddressesAreValidatedAndEncoded() throws {
        #expect(try NetworkShareURL.validate("smb://nas.local/影片").absoluteString == "smb://nas.local/%E5%BD%B1%E7%89%87")
        #expect(try NetworkShareURL.validate("nas.local/Movies").absoluteString == "smb://nas.local/Movies")
        #expect(try NetworkShareURL.validate("SMB://alice@nas.local:4455/Media/2024").absoluteString == "smb://alice@nas.local:4455/Media/2024")
        #expect(try NetworkShareURL.validate("smb://nas.local/My%20Videos").absoluteString == "smb://nas.local/My%20Videos")
        #expect(try NetworkShareURL.validate("smb://nas.local").absoluteString == "smb://nas.local")
        #expect(NetworkShareURL.shareName(try NetworkShareURL.validate("smb://nas.local/影片/剧集")) == "影片")
        for bad in ["smb://alice:secret@nas.local/Media", "smb://nas.local/Media?x=1", "smb://nas.local/Media#top",
                    "afp://nas.local/Media", "http://nas.local/Media", "smb:///Media", "smb://nas.local/../etc", "smb://nas.local:99999/x"] {
            #expect(throws: FlayerError.self) { _ = try NetworkShareURL.validate(bad) }
        }
    }

    @Test func netFSOptionsUseTheLiteralKeys() {
        let guest = NetFSShareMounter.openOptions(guest: true)
        #expect(guest.count == 2 && guest["UIOption"] as? String == "AllowUI" && guest["Guest"] as? Bool == true)
        let user = NetFSShareMounter.openOptions(guest: false)
        #expect(user.count == 1 && user["UIOption"] as? String == "AllowUI")
        #expect(NetFSShareMounter.mountOptions.count == 1 && NetFSShareMounter.mountOptions["SoftMount"] as? Bool == true)
    }

    @Test func netFSStatusCodesMapToUserFacingCategories() {
        let table: [(Int32, FlayerError.Category)] = [
            (-128, .cancelled), (EAUTH, .permissionDenied), (EACCES, .permissionDenied), (-5045, .permissionDenied),
            (-5046, .permissionDenied), (-5999, .permissionDenied), (-6004, .permissionDenied),
            (-5998, .fileNotFound), (-6003, .fileNotFound), (ENOENT, .fileNotFound),
            (ETIMEDOUT, .timeout), (EHOSTUNREACH, .network), (ECONNREFUSED, .network), (ENETUNREACH, .network), (-6602, .network),
        ]
        for (status, category) in table {
            let error = NetFSShareMounter.error(for: status)
            #expect(error.category == category, "status \(status)")
            #expect(!error.message.isEmpty)
        }
    }

    @Test func folderListingKeepsMediaSubtitlesAndFoldersInFinderOrder() throws {
        let root = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try NetworkShareBrowser.entries(in: root)
        #expect(entries.map(\.name) == ["Season 1", "Ep 2.chs.srt", "Ep 2.mkv", "Ep 10.mkv"])
        #expect(entries.map(\.kind) == [.folder, .subtitle, .media, .media])
        #expect(entries[2].size == 3)
    }

    @Test func listingRunsOffTheMainActorAndReportsMissingFolders() async throws {
        let root = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try await NetworkShareBrowser.list(root).count == 4)
        await #expect(throws: FlayerError.self) { _ = try await NetworkShareBrowser.list(root.appendingPathComponent("missing")) }
        #expect(NetworkShareBrowser.mountedNetworkVolumes().allSatisfy { $0.isFileURL })
    }

    @MainActor @Test func mountListAndPlayQueuesTheListedSiblingsAndOpensTheFileItself() async throws {
        let root = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let mounter = FakeShareMounter(mountPoint: root)
        let playlist = PlaylistStore(fileURL: root.appendingPathComponent("queue.json"))
        var opened: [FlayerOpenRequest] = [], subtitles: [URL] = [], dismissed = 0
        let state = NASBrowserState(environment: NASBrowserEnvironment(
            mounter: mounter, playlist: playlist, open: { opened.append($0) }, openItem: { _, _ in },
            loadSubtitle: { subtitles.append($0) },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID) },
            probe: { _ in throw CancellationError() }, dismiss: { dismissed += 1 }))
        let share = FlayerSMBShare(name: "影片", url: try NetworkShareURL.validate("smb://nas.local/影片/Season 1"), guest: true)
        state.connect(share)
        try await Self.wait { !state.loading && !state.path.isEmpty }
        #expect(mounter.mounts.count == 1 && mounter.mounts[0].1 == true)
        // The share URL names a folder below the share: browsing starts there.
        #expect(state.path.last?.target == .folder(root.appendingPathComponent("Season 1", isDirectory: true)))
        #expect(state.files.map(\.name) == ["Inner.mp4"])
        state.path = [.init(title: "影片", target: .folder(root))]
        state.reload()
        try await Self.wait { !state.loading && state.files.count == 4 }

        let subtitle = try #require(state.files.first { $0.kind == .subtitle })
        state.activate(subtitle)
        #expect(subtitles == [subtitle.url] && opened.isEmpty)

        let folder = try #require(state.files.first { $0.kind == .folder })
        state.activate(folder)
        try await Self.wait { !state.loading && state.files.count == 1 }
        #expect(state.path.count == 2)
        state.navigate(to: 0)
        try await Self.wait { !state.loading && state.files.count == 4 }
        #expect(state.path.count == 1)

        let episode = try #require(state.files.first { $0.name == "Ep 10.mkv" })
        state.activate(episode)
        #expect(playlist.items.map(\.url.lastPathComponent) == ["Ep 2.mkv", "Ep 10.mkv"])
        #expect(opened.count == 1 && dismissed == 1)
        guard case .url(let url)? = opened.first?.source else { Issue.record("The file must open as .url, not as a similar-files batch"); return }
        #expect(url == episode.url)

        state.disconnect(share)
        try await Self.wait { mounter.unmounts == [root] }
        #expect(state.selection == nil)
    }

    @MainActor @Test func addingASourceValidatesBeforeAnythingIsSaved() async throws {
        let state = NASBrowserState(environment: NASBrowserEnvironment(
            mounter: FakeShareMounter(mountPoint: FileManager.default.temporaryDirectory), playlist: PlaylistStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("nas-\(UUID().uuidString).json")),
            open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID) },
            probe: { try await MediaServerClient.probe($0) }, dismiss: {}))
        #expect(state.makeShare(address: "smb://u:p@nas.local/x", name: "", guest: false) == nil)
        #expect(state.error != nil)
        let share = try #require(state.makeShare(address: "nas.local/影片", name: " ", guest: false))
        #expect(share.name == "影片" && share.url.absoluteString == "smb://nas.local/%E5%BD%B1%E7%89%87")

        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        #expect(await state.addServer(address: base.absoluteString, userName: MockMediaServer.userName, password: "wrong-fake") == nil)
        #expect(state.error == "用户名或密码不正确")
        let account = try #require(await state.addServer(address: base.absoluteString, userName: MockMediaServer.userName, password: MockMediaServer.password))
        #expect(account.kind == .jellyfin && account.userID == "user01" && state.error == nil)
        mock.server.stop()
    }

    @MainActor @Test func playlistFilesOnAShareOpenAsPlaylistsAndCueSheetsAsMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-share-lists-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("abc".utf8).write(to: root.appendingPathComponent("A.mkv"))
        try Data("A.mkv\n".utf8).write(to: root.appendingPathComponent("List.m3u"))
        try Data("FILE \"A.flac\" WAVE\n".utf8).write(to: root.appendingPathComponent("Album.cue"))
        let playlist = PlaylistStore(fileURL: root.appendingPathComponent("queue.json"))
        var opened: [FlayerOpenRequest] = []
        let state = NASBrowserState(environment: Self.environment(mountPoint: root, playlist: playlist, open: { opened.append($0) }))
        state.selectVolume(root)
        try await Self.wait { !state.loading && state.files.count == 3 }

        state.activate(try #require(state.files.first { $0.name == "List.m3u" }))
        guard case .playlist(let list)? = opened.last?.source else { Issue.record("A playlist file must open as a playlist"); return }
        #expect(list.lastPathComponent == "List.m3u" && playlist.items.isEmpty)
        state.activate(try #require(state.files.first { $0.name == "Album.cue" }))
        guard case .url(let cue)? = opened.last?.source else { Issue.record("A cue sheet stays media, as from Finder"); return }
        #expect(cue.lastPathComponent == "Album.cue" && playlist.items.isEmpty)
    }

    @MainActor @Test func postersAreAskedForAgainAfterAFailureAndLateAnswersAreDropped() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (_, store) = mock.client(base: base)
        let state = NASBrowserState(environment: Self.environment(
            makeClient: { MediaServerClient(account: $0, tokens: store, deviceID: MockMediaServer.deviceID, timeout: 10) }))
        let account = mock.account(base: base)
        state.selectServer(account)
        try await Self.wait { !state.loading && !state.items.isEmpty }
        state.activate(try #require(state.items.first { $0.id == "lib01" }))
        try await Self.wait { !state.loading && state.items.count == 3 }
        let movie = try #require(state.items.first { $0.id == "item01" })
        let posterPath = "/Items/item01/Images/Primary"

        // The default answer is no image: the next appearance asks again.
        let first = await state.poster(for: movie)
        let second = await state.poster(for: movie)
        #expect(mock.requests.filter { $0.path == posterPath }.count == 2 && first == nil && second == nil && state.posterCache.count == 0)

        // An answer that arrives after another place was chosen is dropped.
        mock.configure { $0.image = Self.png; $0.imageDelay = 0.5 }
        let late = Task { await state.poster(for: movie) }
        try await Self.wait { mock.requests.filter { $0.path == posterPath }.count == 3 }
        state.selectServer(account)
        let lateImage = await late.value
        #expect(lateImage == nil && state.posterCache.count == 0)
        mock.configure { $0.imageDelay = 0 }
        let fresh = await state.poster(for: movie)
        #expect(fresh != nil && state.posterCache.count == 1)
    }

    @MainActor @Test func cancellingTheAddServerFormAbandonsItsSignIn() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let root = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemoryMediaServerTokenStore()
        let gate = NASTestGate()
        let state = NASBrowserState(environment: Self.environment(
            mountPoint: root,
            makeClient: { MediaServerClient(account: $0, tokens: store, deviceID: MockMediaServer.deviceID, timeout: 10) },
            probe: { url in await gate.wait(); return try await MediaServerClient.probe(url) }))
        var saved: [MediaServerAccount] = []
        state.form = .server
        state.submitServer(address: base.absoluteString, userName: MockMediaServer.userName, password: MockMediaServer.password,
                           isSaved: { _ in false }, save: { saved.append($0) })
        try await Self.wait { state.loading }
        state.form = nil  // 取消
        #expect(!state.loading)
        state.selectVolume(root)
        gate.open()
        try await Self.wait { !state.loading && state.files.count == 4 }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(saved.isEmpty && store.all.isEmpty && state.selection == .volume(root))
        #expect(!mock.requests.contains { $0.path == "/Users/AuthenticateByName" })
    }

    @MainActor @Test func aSignInCancelledAfterTheTokenArrivedGivesItBack() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let store = NASHookTokenStore()
        let state = NASBrowserState(environment: Self.environment(
            makeClient: { MediaServerClient(account: $0, tokens: store, deviceID: MockMediaServer.deviceID, timeout: 10) },
            probe: { try await MediaServerClient.probe($0) }))
        // 取消 lands right after the token was written, before the sign-in resumes.
        store.onStore = { DispatchQueue.main.async { MainActor.assumeIsolated { state.form = nil } } }
        var saved: [MediaServerAccount] = []
        state.form = .server
        state.submitServer(address: base.absoluteString, userName: MockMediaServer.userName, password: MockMediaServer.password,
                           isSaved: { _ in false }, save: { saved.append($0) })
        try await Self.wait { mock.requests.contains { $0.path == "/Sessions/Logout" } }
        #expect(saved.isEmpty && store.all.isEmpty && state.selection == nil)
        #expect(mock.isAuthorized(try #require(mock.requests.last { $0.path == "/Sessions/Logout" })))
    }

    @Test func preferencesKeepSharesAndServersButNoSecrets() throws {
        var prefs = FlayerPreferences()
        #expect(prefs.smbShares.isEmpty && prefs.mediaServers.isEmpty && prefs.mediaServerReportProgress && prefs.mediaServerDeviceID.isEmpty)
        prefs.smbShares = [FlayerSMBShare(name: "影片", url: try NetworkShareURL.validate("smb://nas.local/影片"), guest: true)]
        prefs.mediaServers = [MediaServerAccount(kind: .emby, name: "家庭影院", baseURL: URL(string: "http://nas.local:8096")!,
                                                 userName: "tester", userID: "user01", serverID: "server01")]
        prefs.mediaServerDeviceID = MockMediaServer.deviceID
        prefs.mediaServerReportProgress = false
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: data)
        #expect(decoded == prefs)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains(MockMediaServer.token) && !text.lowercased().contains("password") && !text.contains("AccessToken"))

        // Older files without the new keys, or with a damaged entry, still load.
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "smbShares"); object["mediaServers"] = "damaged"
        let tolerant = try JSONDecoder().decode(FlayerPreferences.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(tolerant.smbShares.isEmpty && tolerant.mediaServers.isEmpty && tolerant.mediaServerReportProgress == false)
    }

    /// Ep 2.mkv, Ep 10.mkv, Ep 2.chs.srt, Season 1/Inner.mp4, plus entries the listing must skip.
    private static func makeFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-share-" + UUID().uuidString, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent("Season 1"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("@eaDir"), withIntermediateDirectories: true)
        for name in ["Ep 10.mkv", "Ep 2.mkv", "Ep 2.chs.srt", ".hidden.mkv", "notes.txt", "Season 1/Inner.mp4", "@eaDir/thumb.mkv"] {
            try Data("abc".utf8).write(to: root.appendingPathComponent(name))
        }
        return root
    }

    @MainActor private static func environment(mountPoint: URL = FileManager.default.temporaryDirectory, playlist: PlaylistStore? = nil,
                                               open: @escaping (FlayerOpenRequest) -> Void = { _ in },
                                               makeClient: @escaping (MediaServerAccount) -> MediaServerClient = {
                                                   MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID)
                                               },
                                               probe: @escaping (URL) async throws -> MediaServerClient.ServerInfo = { _ in throw CancellationError() }) -> NASBrowserEnvironment {
        NASBrowserEnvironment(
            mounter: FakeShareMounter(mountPoint: mountPoint),
            playlist: playlist ?? PlaylistStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("nas-\(UUID().uuidString).json")),
            open: open, openItem: { _, _ in }, loadSubtitle: { _ in }, makeClient: makeClient, probe: probe, dismiss: {})
    }

    /// A 2×2 PNG.
    static let png: Data = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }()

    @MainActor private static func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<250 { if predicate() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        throw MPVBackendError.timedOut
    }
}

/// Holds a step until the test lets it go.
@MainActor final class NASTestGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
}

/// An in-memory token store that announces each stored token.
final class NASHookTokenStore: MediaServerTokenStoring, @unchecked Sendable {
    private let base = MemoryMediaServerTokenStore()
    var onStore: (() -> Void)?
    func token(for account: String) throws -> String? { try base.token(for: account) }
    func setToken(_ token: String?, for account: String) throws {
        try base.setToken(token, for: account)
        if token != nil { onStore?() }
    }
    var all: [String: String] { base.all }
}
