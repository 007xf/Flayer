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

    @Test func coreIOSMBLeasesNeverUnmountBorrowedOrReplacedVolumesAndRetryBusy() async throws {
        let pool = SMBMountLeasePool(), volume = URL(fileURLWithPath: "/synthetic-volume"), log = IOCount()
        let stable: @Sendable (URL) -> String? = { _ in "mount-1" }
        for owned in [false, true] {
            let op: @Sendable () async throws -> SMBMountAcquisition = {
                SMBMountAcquisition(volume: volume, stamp: "mount-1", created: owned)
            }
            let first = try await pool.acquire("alice", current: stable, operation: op)
            let second = try await pool.acquire("alice", current: stable) { Issue.record("duplicate mount"); return try await op() }
            try await pool.release(first, current: stable) { _ in await log.increment() }
            #expect(await log.value == 0)
            if owned {
                await #expect(throws: POSIXError.self) {
                    try await pool.release(second, current: stable) { _ in throw POSIXError(.EBUSY) }
                }
            }
            try await pool.release(second, current: stable) { _ in await log.increment() }
            #expect(await log.value == (owned ? 1 : 0))
        }
        let reference = try await pool.acquire("alice", current: stable) {
            SMBMountAcquisition(volume: volume, stamp: "mount-1", created: true)
        }
        try await pool.release(reference, current: { _ in "replacement" }) { _ in await log.increment() }
        #expect(await log.value == 1)
        let a = URL(string: "smb://alice@fixture.test:445/Video")!
        #expect(NetFSShareMounter.matches(a, request: URL(string: "smb://alice@fixture.test/video/sub")!, guest: false))
        #expect(!NetFSShareMounter.matches(a, request: URL(string: "smb://alice@fixture.test:1445/video")!, guest: false))
        #expect(!NetFSShareMounter.matches(a, request: URL(string: "smb://bob@fixture.test/video")!, guest: false))
        #expect(!NetFSShareMounter.matches(a, request: a, guest: true))
        #expect(!NetFSShareMounter.matches(a, request: URL(string: "smb://fixture.test/video")!, guest: false))
    }
    @Test func coreIORemoteMetadataCannotStatAnUnrelatedLocalPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1,2,3]).write(to: root); defer { try? FileManager.default.removeItem(at: root) }
        var url = URLComponents(); url.scheme = "https"; url.host = "fixture.invalid"; url.path = root.path
        #expect(MediaProbe.localFileSize(for: root) == 3)
        #expect(MediaProbe.localFileSize(for: try #require(url.url)) == nil)
    }

    private actor IOCount { var value = 0; func increment() { value += 1 } }
    @Test func coreIOCancelledSMBNavigationDoesNotRunQueuedDirectoryCalls() async throws {
        let gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        let key = UUID().uuidString, file = URL(fileURLWithPath: "/synthetic-volume/file")
        let first = Task { try await NetworkShareBrowser.list(file, volumeKey: key) { _ in
            started.signal(); _ = gate.wait(timeout: .now() + 3)
            return []
        } }
        try #require(started.wait(timeout: .now() + 2) == .success)
        let stale = (1...10).map { _ in Task {
            try await NetworkShareBrowser.list(file, volumeKey: key) { _ in
                Issue.record("cancelled directory read reached enumerator"); return []
            }
        } }
        for task in stale { task.cancel() }
        let latest = Task { try await NetworkShareBrowser.list(file, volumeKey: key) { _ in [] } }
        for task in stale { await #expect(throws: CancellationError.self) { try await task.value } }
        gate.signal()
        #expect(try await first.value.isEmpty)
        #expect(try await latest.value.isEmpty)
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

    @Test func volumeFilterTableIncludesNetworkAndUserFuseAndExcludesLocalSystemAndDiskImages() {
        typealias Info = NetworkShareBrowser.MountedVolumeInfo
        let cases: [(String, Info, Bool)] = [
            // Included: classic network filesystems
            ("smbfs", Info(mountPoint: URL(fileURLWithPath: "/Volumes/Media"), fileSystemType: "smbfs", mountSource: "//alice@nas.local/Media", flags: 0), true),
            ("afpfs", Info(mountPoint: URL(fileURLWithPath: "/Volumes/Archive"), fileSystemType: "afpfs", mountSource: "afp://nas.local/Archive", flags: 0), true),
            ("nfs remote", Info(mountPoint: URL(fileURLWithPath: "/Volumes/Movies"), fileSystemType: "nfs", mountSource: "nas.local:/export/movies", flags: 0), true),
            ("nfs loopback", Info(mountPoint: URL(fileURLWithPath: "/Users/example/Quark"), fileSystemType: "nfs", mountSource: "127.0.0.1:/", flags: UInt32(MNT_NODEV | MNT_NOSUID)), true),
            ("webdav", Info(mountPoint: URL(fileURLWithPath: "/Volumes/CloudDAV"), fileSystemType: "webdav", mountSource: "https://dav.example.com/files", flags: 0), true),
            // Included: user-mounted FUSE styles (including with MNT_LOCAL set, and regardless of volume name)
            ("macfuse Quark", Info(mountPoint: URL(fileURLWithPath: "/Users/example/Quark"), fileSystemType: "macfuse", mountSource: "quark:", flags: UInt32(MNT_NODEV | MNT_NOSUID)), true),
            ("macfuse with MNT_LOCAL", Info(mountPoint: URL(fileURLWithPath: "/Users/example/CloudMedia"), fileSystemType: "macfuse", mountSource: "remote:", flags: UInt32(MNT_LOCAL | MNT_NODEV | MNT_NOSUID)), true),
            ("osxfuse", Info(mountPoint: URL(fileURLWithPath: "/Volumes/LegacyFuse"), fileSystemType: "osxfuse", mountSource: "rclone:", flags: UInt32(MNT_LOCAL)), true),
            ("osxfusefs", Info(mountPoint: URL(fileURLWithPath: "/Volumes/OldFuse"), fileSystemType: "osxfusefs", mountSource: "rclone:", flags: 0), true),
            ("fuse-t", Info(mountPoint: URL(fileURLWithPath: "/Volumes/FuseTDrive"), fileSystemType: "fuse-t", mountSource: "fuse-t:drive", flags: 0), true),
            ("fusefs", Info(mountPoint: URL(fileURLWithPath: "/Users/example/MountedDrive"), fileSystemType: "fusefs", mountSource: "drive:", flags: 0), true),
            // Excluded: boot volume, local disks, disk images, system mounts, and name-only traps
            ("boot apfs", Info(mountPoint: URL(fileURLWithPath: "/"), fileSystemType: "apfs", mountSource: "/dev/disk3s1s1", flags: UInt32(MNT_ROOTFS | MNT_LOCAL)), false),
            ("boot nfs root flag", Info(mountPoint: URL(fileURLWithPath: "/"), fileSystemType: "nfs", mountSource: "127.0.0.1:/", flags: UInt32(MNT_ROOTFS)), false),
            ("system data volume", Info(mountPoint: URL(fileURLWithPath: "/System/Volumes/Data"), fileSystemType: "apfs", mountSource: "/dev/disk3s5", flags: UInt32(MNT_LOCAL | MNT_DONTBROWSE), extendedFlags: UInt32(MNT_EXT_ROOT_DATA_VOL)), false),
            ("local apfs", Info(mountPoint: URL(fileURLWithPath: "/Volumes/ExternalSSD"), fileSystemType: "apfs", mountSource: "/dev/disk4s1", flags: UInt32(MNT_LOCAL)), false),
            ("local apfs named Quark", Info(mountPoint: URL(fileURLWithPath: "/Volumes/Quark"), fileSystemType: "apfs", mountSource: "/dev/disk5s1", flags: UInt32(MNT_LOCAL)), false),
            ("local hfs", Info(mountPoint: URL(fileURLWithPath: "/Volumes/BackupHFS"), fileSystemType: "hfs", mountSource: "/dev/disk6s2", flags: UInt32(MNT_LOCAL)), false),
            ("apfs disk image", Info(mountPoint: URL(fileURLWithPath: "/Volumes/Installer"), fileSystemType: "apfs", mountSource: "/dev/disk7s1", flags: UInt32(MNT_LOCAL | MNT_RDONLY | MNT_QUARANTINE)), false),
            ("hfs disk image", Info(mountPoint: URL(fileURLWithPath: "/Volumes/AppDMG"), fileSystemType: "hfs", mountSource: "/dev/disk8s1", flags: UInt32(MNT_LOCAL | MNT_RDONLY)), false),
            ("udf iso disk image", Info(mountPoint: URL(fileURLWithPath: "/Volumes/DiscISO"), fileSystemType: "udf", mountSource: "/dev/disk9", flags: UInt32(MNT_LOCAL | MNT_RDONLY)), false),
            ("dev disk source even if fuse", Info(mountPoint: URL(fileURLWithPath: "/Volumes/FakeFuseDMG"), fileSystemType: "macfuse", mountSource: "/dev/disk10s1", flags: UInt32(MNT_RDONLY)), false),
            ("hidden macfuse dontbrowse", Info(mountPoint: URL(fileURLWithPath: "/Users/example/Hidden"), fileSystemType: "macfuse", mountSource: "internal:", flags: UInt32(MNT_DONTBROWSE)), false),
            ("automounted nfs", Info(mountPoint: URL(fileURLWithPath: "/net/host/share"), fileSystemType: "nfs", mountSource: "host:/share", flags: UInt32(MNT_AUTOMOUNTED)), false),
            ("system path macfuse", Info(mountPoint: URL(fileURLWithPath: "/System/Volumes/FuseInternal"), fileSystemType: "macfuse", mountSource: "sys:", flags: 0), false),
            ("devfs", Info(mountPoint: URL(fileURLWithPath: "/dev"), fileSystemType: "devfs", mountSource: "devfs", flags: UInt32(MNT_DONTBROWSE)), false),
            ("autofs", Info(mountPoint: URL(fileURLWithPath: "/System/Volumes/Data/home"), fileSystemType: "autofs", mountSource: "map auto_home", flags: UInt32(MNT_DONTBROWSE | MNT_AUTOMOUNTED)), false),
        ]
        for (label, info, expected) in cases {
            #expect(NetworkShareBrowser.shouldListAsNetworkVolume(info) == expected, "\(label)")
        }

        // Deduplication and Finder-order sorting through mountedNetworkVolumes(mounts:).
        let duplicate = Info(mountPoint: URL(fileURLWithPath: "/Users/example/Quark"), fileSystemType: "macfuse", mountSource: "quark:")
        let listed = NetworkShareBrowser.mountedNetworkVolumes(mounts: { cases.map(\.1) + [duplicate] })
        #expect(listed.map(\.lastPathComponent) == ["Archive", "CloudDAV", "CloudMedia", "FuseTDrive", "LegacyFuse", "Media", "MountedDrive", "Movies", "OldFuse", "Quark"])
    }

    @MainActor @Test func aListedFuseVolumeOpensAndPlaysLikeAnyMountedVolume() async throws {
        let root = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let playlist = PlaylistStore(fileURL: root.appendingPathComponent("queue.json"))
        var opened: [FlayerOpenRequest] = [], dismissed = 0
        let env = NASBrowserEnvironment(
            mounter: FakeShareMounter(mountPoint: root), playlist: playlist,
            open: { opened.append($0) }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID) },
            probe: { _ in throw CancellationError() }, dismiss: { dismissed += 1 },
            mountedVolumes: {
                NetworkShareBrowser.mountedNetworkVolumes(mounts: {
                    [.init(mountPoint: root, fileSystemType: "macfuse", mountSource: "quark:", flags: UInt32(MNT_NODEV | MNT_NOSUID))]
                })
            })
        let state = NASBrowserState(environment: env)
        state.refreshVolumes()
        #expect(state.volumes == [root.standardizedFileURL])
        state.selectVolume(try #require(state.volumes.first))
        try await Self.wait { !state.loading && state.files.count == 4 }
        let episode = try #require(state.files.first { $0.name == "Ep 2.mkv" })
        state.activate(episode)
        #expect(dismissed == 1 && opened.count == 1)
        guard case .url(let url)? = opened.first?.source else { Issue.record("expected .url"); return }
        #expect(url == episode.url)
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

    // MARK: Where the shares were opened

    /// Each share at a place of its name, as under `/Volumes`.
    private struct PlacesMounter: NetworkShareMounting {
        let root: URL
        func mount(_ url: URL, guest: Bool) async throws -> URL { root.appendingPathComponent(NetworkShareURL.shareName(url) ?? "", isDirectory: true) }
        func unmount(_ volume: URL) async throws {}
    }

    /// Browsers of one application after another, on the preferences of one session.
    @MainActor private final class ShareWorld {
        let root: URL, session: FlayerSession, preferences: FlayerPreferencesStore, shares: [FlayerSMBShare]

        init(_ addresses: [String]) throws {
            root = try NetworkShareTests.makeFolder()
            for name in ["Media/Films", "Media/Series", "Other"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
            shares = try addresses.map { FlayerSMBShare(name: $0, url: try NetworkShareURL.validate($0)) }
            preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"), mediaServerTokens: MemoryMediaServerTokenStore())
            preferences.value.smbShares = shares
            session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: true),
                                                                    playlist: PlaylistStore(fileURL: root.appendingPathComponent("playlist.json")),
                                                                    library: MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))))
            preferences.attach(to: session)
        }
        func browser() -> NASBrowserState {
            let state = NASBrowserState(environment: NASBrowserEnvironment(
                mounter: PlacesMounter(root: root), playlist: session.controller.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: MockMediaServer.deviceID) }, probe: { _ in throw CancellationError() }, dismiss: {},
                mountedVolumes: { [] }, savedShares: { [unowned self] in shares }))
            session.driveBrowser = state
            return state
        }
        func open(_ index: Int, in state: NASBrowserState, stays: Bool = false) async throws {
            state.connect(shares[index])
            try await NetworkShareTests.wait { !state.loading && !state.path.isEmpty }
            guard !stays else { return }
            state.disconnect(shares[index])
            try await NetworkShareTests.wait { state.mountedShares[self.shares[index].id] == nil }
        }
        /// The folders below the place of all mounts.
        func roots(_ state: NASBrowserState) -> [String?] {
            state.refreshVolumes()
            return state.artPlaces(shares.map { DriveSourceItem(id: $0.name, kind: .share, title: $0.name, status: .needsConnect, place: .share($0.id)) })
                .map { $0.root.map { $0.standardizedFileURL.pathComponents.dropFirst(root.standardizedFileURL.pathComponents.count).joined(separator: "/") } }
        }

        /// Closed also where the test stops with an error.
        static func with(_ addresses: [String], _ test: (ShareWorld) async throws -> Void) async throws {
            let world = try ShareWorld(addresses)
            let result: Result<Void, any Error>
            do { result = .success(try await test(world)) } catch { result = .failure(error) }
            await world.session.controller.shutdown()
            world.session.controller.library.close()
            try? FileManager.default.removeItem(at: world.root)
            try result.get()
        }
    }
    private static let twoServers = ["smb://one.local/Media", "smb://two.local/Media"]

    /// Two servers with a share of one name are mounted at the same place, one after the other. Nothing is written down.
    @MainActor @Test func aShareAtThePlaceOfAnotherTakesItsFilmsWithIt() async throws {
        try await ShareWorld.with(Self.twoServers) { world in
            let state = world.browser()
            #expect(world.roots(state) == [nil, nil])
            try await world.open(0, in: state)
            #expect(world.roots(state) == ["Media", nil], "its films are known though it is not mounted")
            try await world.open(1, in: state)
            #expect(world.roots(state) == [nil, "Media"])
            #expect(world.roots(world.browser()) == [nil, nil], "the next start knows nothing of it")
            state.forgetShareFolders()
            #expect(world.roots(state) == [nil, nil])
        }
    }

    @MainActor @Test func twoSavedFoldersOfOneShareKeepTheirFilms() async throws {
        try await ShareWorld.with(["smb://anna@one.local/Media/Films", "smb://anna@one.local/Media/Series"]) { world in
            let state = world.browser()
            for index in [0, 1] { try await world.open(index, in: state) }
            #expect(world.roots(state) == ["Media/Films", "Media/Series"])
        }
    }

    /// What is connected now stays on the page.
    @MainActor @Test func theBrowserForgetsTheSharesWithTheHistory() async throws {
        for isCleared in [true, false] {
            try await ShareWorld.with(["smb://anna@one.local/Media", "smb://anna@one.local/Other"]) { world in
                let state = world.browser()
                try await world.open(0, in: state)
                try await world.open(1, in: state, stays: true)
                if isCleared { #expect(world.session.home.clearPlayHistory().didCommit) } else { world.preferences.value.persistHistory = false }
                #expect(world.roots(state) == [nil, "Other"], "cleared: \(isCleared)")
            }
        }
    }

    /// Nothing that was opened without a history is known once there is one again.
    @MainActor @Test func whatWasOpenedWithoutAHistoryIsForgottenWhenItIsSwitchedOn() async throws {
        try await ShareWorld.with(["smb://anna@one.local/Media", "smb://anna@one.local/Other"]) { world in
            let state = world.browser()
            world.preferences.value.persistHistory = false
            try await world.open(0, in: state)
            try await world.open(1, in: state, stays: true)
            world.preferences.value.persistHistory = true
            #expect(world.roots(state) == [nil, "Other"], "what is connected stays")
        }
    }

    /// Both ways between this version and the last one.
    @MainActor @Test func thePreferencesGoToTheLastVersionAndBack() throws {
        struct Last: Decodable { let version: Int, persistHistory: Bool, smbShares: [FlayerSMBShare], onlinePosterMatching: Bool }
        let id = UUID(uuidString: "6F1A2B3C-0000-4000-8000-000000000001")!
        let old = """
            {"version":1,"persistHistory":true,"onlinePosterMatching":false,"resumePlayback":true,"smbShares":[{"id":"\(id.uuidString)","name":"Media","url":"smb:\\/\\/anna@one.local\\/Media","guest":false}],
             "webDAVServers":[],"mediaServers":[],"driveBrowserLayout":"list"}
            """
        let preferences = try JSONDecoder().decode(FlayerPreferences.self, from: Data(old.utf8))
        #expect(preferences.smbShares.map(\.id) == [id] && preferences.smbShares[0].url.absoluteString == "smb://anna@one.local/Media")
        #expect(!preferences.onlinePosterMatching && preferences.driveBrowserLayout == .list)
        let written = try JSONEncoder().encode(preferences), last = try JSONDecoder().decode(Last.self, from: written)
        #expect(!String(decoding: written, as: UTF8.self).contains("hareFolders"), "where a share was opened is not written down")
        #expect(last.version == 1 && last.persistHistory && !last.onlinePosterMatching && last.smbShares == preferences.smbShares)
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

    @MainActor fileprivate static func wait(_ predicate: () -> Bool) async throws {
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
