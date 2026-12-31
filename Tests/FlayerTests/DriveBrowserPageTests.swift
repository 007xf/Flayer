import AppKit
import Foundation
import Testing
@testable import Flayer

// Stage U1 of the drive browser: hosts, navigation, root page, page header, folder states, footnote (spec 1, 2.1, 2.2, 2.6, 2.7).
// No real waiting: timers are the browser state's injected sleeper, listings are gated fakes.

// MARK: - Fakes

/// A sleeper the test drives: every `sleep` suspends until `release()`.
@MainActor private final class ManualSleeper {
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private(set) var requested: [Duration] = []

    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    var pending: Int { waiting.count }

    func release() {
        let next = waiting
        waiting = []
        for continuation in next { continuation.resume() }
    }
}

/// A drive whose listing answers when the test says so (or fails with the error it is given).
final class GatedDrive: RemoteDriveProvider, @unchecked Sendable {
    let id: String
    let displayName: String
    let host: String
    let rootFolder: RemoteDriveFolder
    private let lock = NSLock()
    private var gates: [CheckedContinuation<[NetworkShareEntry], Error>] = []
    private var immediate: [Result<[NetworkShareEntry], Error>] = []

    init(id: String = "webdav-home", displayName: String = "Home", host: String = "drive.example") {
        self.id = id
        self.displayName = displayName
        self.host = host
        self.rootFolder = RemoteDriveFolder(url: URL(string: "https://\(host)/dav/")!)
    }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        lock.lock()
        if !immediate.isEmpty { let next = immediate.removeFirst(); lock.unlock(); return try next.get() }
        lock.unlock()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); gates.append(continuation); lock.unlock()
        }
    }

    var waiting: Int { lock.lock(); defer { lock.unlock() }; return gates.count }
    func answer(_ result: Result<[NetworkShareEntry], Error>) {
        lock.lock(); let next = gates; gates = []; lock.unlock()
        for gate in next { gate.resume(with: result) }
    }
    func answerNext(_ result: Result<[NetworkShareEntry], Error>) { lock.lock(); immediate.append(result); lock.unlock() }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { throw URLError(.notConnectedToInternet) }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.notConnectedToInternet) }
    func ownership(of url: URL) -> Int? { url.host == host ? 1 : nil }
}

/// Deterministic, cancellation-safe sleeper for `LiveDrivePictureService` in page-level integration tests (no real waiting).
private final class PagePictureSleeper: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }
    private let lock = NSLock()
    private var waiters: [Waiter] = []
    private var countObservers: [(target: Int, duration: Duration?, exact: Bool, continuation: CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let observers: [CheckedContinuation<Void, Never>] = lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return []
                    }
                    waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
                    return readyObserversLocked()
                }
                for obs in observers { obs.resume() }
            }
        } onCancel: {
            let (removed, observers): (Waiter?, [CheckedContinuation<Void, Never>]) = lock.withLock {
                guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return (nil, []) }
                let item = waiters.remove(at: idx)
                return (item, readyObserversLocked())
            }
            removed?.continuation.resume(throwing: CancellationError())
            for obs in observers { obs.resume() }
        }
    }

    func waitForActiveWaiters(_ count: Int, matching duration: Duration? = nil) async {
        await withCheckedContinuation { continuation in
            let already = lock.withLock { () -> Bool in
                let current = duration == nil ? waiters.count : waiters.filter { $0.duration == duration }.count
                if current >= count { return true }
                countObservers.append((count, duration, false, continuation))
                return false
            }
            if already { continuation.resume() }
        }
    }

    func waitForExactActiveCount(_ count: Int, matching duration: Duration? = nil) async {
        await withCheckedContinuation { continuation in
            let already = lock.withLock { () -> Bool in
                let current = duration == nil ? waiters.count : waiters.filter { $0.duration == duration }.count
                if current == count { return true }
                countObservers.append((count, duration, true, continuation))
                return false
            }
            if already { continuation.resume() }
        }
    }

    func fireAll(matching duration: Duration? = nil) {
        let (toFire, observers): ([Waiter], [CheckedContinuation<Void, Never>]) = lock.withLock {
            let matching = duration == nil ? waiters : waiters.filter { $0.duration == duration }
            if let duration { waiters.removeAll { $0.duration == duration } } else { waiters.removeAll() }
            return (matching, readyObserversLocked())
        }
        for w in toFire { w.continuation.resume() }
        for obs in observers { obs.resume() }
    }

    private func readyObserversLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        countObservers.removeAll { item in
            let current = item.duration == nil ? waiters.count : waiters.filter { $0.duration == item.duration }.count
            let hit = item.exact ? (current == item.target) : (current >= item.target)
            if hit { ready.append(item.continuation) }
            return hit
        }
        return ready
    }
}

/// Deterministic reader gate for page-level slow-drive integration tests (no real waiting).
private final class PageReaderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var started: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var pendingReleases: [String: Int] = [:]
    private var startedWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var autoRelease = false

    func enter(_ name: String) async {
        await withCheckedContinuation { cont in
            let (resumeNow, notify) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                started.insert(name)
                let notify = startedWaiters.removeValue(forKey: name) ?? []
                if autoRelease {
                    return (true, notify)
                }
                if let pending = pendingReleases[name], pending > 0 {
                    if pending == 1 { pendingReleases.removeValue(forKey: name) } else { pendingReleases[name] = pending - 1 }
                    return (true, notify)
                }
                waiters[name, default: []].append(cont)
                return (false, notify)
            }
            for waiter in notify { waiter.resume() }
            if resumeNow { cont.resume() }
        }
    }

    func waitStarted(_ name: String) async {
        await withCheckedContinuation { cont in
            let already = lock.withLock { () -> Bool in
                if started.contains(name) { return true }
                startedWaiters[name, default: []].append(cont)
                return false
            }
            if already { cont.resume() }
        }
    }

    func release(_ name: String) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            if var list = waiters[name], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty { waiters.removeValue(forKey: name) } else { waiters[name] = list }
                return first
            }
            pendingReleases[name, default: 0] += 1
            return nil
        }
        cont?.resume()
    }

    func waiterCount(for name: String) -> Int {
        lock.withLock { waiters[name]?.count ?? 0 }
    }

    func releaseAllAndAutoRelease() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock {
            autoRelease = true
            let list = waiters.values.flatMap { $0 }
            waiters.removeAll()
            pendingReleases.removeAll()
            return list
        }
        for cont in all { cont.resume() }
    }
}

private func entry(_ name: String, _ kind: NetworkShareEntry.Kind = .media, size: Int64? = 1_000, modified: Date? = nil, folder: String = "", host: String = "drive.example") -> NetworkShareEntry {
    NetworkShareEntry(url: URL(string: "https://\(host)/dav/" + folder + name.replacingOccurrences(of: " ", with: "%20"))!, name: name, kind: kind, size: size, modified: modified)
}

@MainActor private func yieldUntil(_ condition: () -> Bool) async throws {
    if await wait(until: condition) { return }
    throw MPVBackendError.timedOut
}

@MainActor private struct Rig {
    let state: NASBrowserState
    let drive: GatedDrive
    let sleeper: ManualSleeper
    let watch: FakeDriveWatchStore
    let pictures: FakeDrivePictureService

    init(drive: GatedDrive = GatedDrive()) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DrivePage-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sleeper = ManualSleeper()
        let environment = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { try await sleeper.sleep($0) })
        let watch = FakeDriveWatchStore(), pictures = FakeDrivePictureService()
        self.state = NASBrowserState(environment: environment, services: .fakes(watch: watch, pictures: pictures))
        self.drive = drive; self.sleeper = sleeper; self.watch = watch; self.pictures = pictures
        state.refreshDrives()
    }
}

// MARK: - Hosts, routes, keys (1.1, 1.2)

@MainActor @Suite struct DriveBrowserHostTests {
    @Test func theEntryPointsOpenThePageWhileNothingPlaysAndThePanelOtherwise() {
        #expect(DriveBrowserHost.forEntryPoint(hasMedia: false) == .page)
        #expect(DriveBrowserHost.forEntryPoint(hasMedia: true) == .overlay)
    }

    @Test func theBrowserIsAPageOfTheHomeColumnAndSurvivesPlayback() {
        var navigation = HomeNavigation()
        navigation.select(.drives)
        #expect(navigation.route == .drives && navigation.route.page == .drives && navigation.route.titleKey == nil)
        // Playback starting and ending does not move the column away from the page (its own levels live in the browser state).
        navigation.mediaChanged(url: URL(fileURLWithPath: "/tmp/a.mkv"), hasMedia: true)
        navigation.mediaChanged(url: nil, hasMedia: false)
        #expect(navigation.route == .drives)
        navigation.select(.recents)
        #expect(navigation.route == .recents)
        navigation.select(.home)
        navigation.openTitle(key: "t")
        #expect(navigation.back() && navigation.route == .home)
        for page in [HomePage.home, .recents, .drives, .cinema] { #expect(HomeRoute.root(of: page).page == page) }
    }

    @Test func theBrowserIsOnScreenAsThePageWithoutMediaOrAsThePanel() {
        let ui = FlayerUIState()
        #expect(!ui.driveBrowserOnScreen(hasMedia: false))
        ui.navigation.select(.drives)
        #expect(ui.driveBrowserOnScreen(hasMedia: false))
        #expect(!ui.driveBrowserOnScreen(hasMedia: true), "while media plays only the panel counts")
        ui.overlay = .nasBrowser
        #expect(ui.driveBrowserOnScreen(hasMedia: true))
        ui.overlay = .palette
        #expect(!ui.driveBrowserOnScreen(hasMedia: false), "another overlay hides the page")
    }

    /// Open point of the spec, answered in code: the window's key monitor runs before the menu, and with the classic layout Ctrl+1, Ctrl+2 and Ctrl+R
    /// are bound (⌘1, ⌘2, ⌘R), so in the page host they would have run the playlist sort and the sharpen toggle. The router now leaves them to the
    /// menu items while the browser is on screen.
    @Test func theBrowserHasCommandOneTwoAndRBeforeTheClassicLayout() {
        let browser = FlayerKeyContext(driveBrowserOnScreen: true)
        for code in [UInt16(18), 19, 15] {
            #expect(FlayerKeyRouting.route(keyCode: code, flags: .command, browser) == .passThrough, "key \(code)")
            #expect(FlayerKeyRouting.route(keyCode: code, flags: .command, FlayerKeyContext()) == .player, "key \(code) is the player's without the browser")
            #expect(FlayerKeyRouting.route(keyCode: code, flags: [.command, .shift], browser) == .player, "only the plain chord")
            #expect(FlayerKeyRouting.route(keyCode: code, flags: [], browser) == .player)
        }
        // Other chords keep going to the bindings.
        #expect(FlayerKeyRouting.route(keyCode: 0, flags: .command, browser) == .player)
        #expect(FlayerKeyRouting.isDriveBrowserChord(keyCode: 18, flags: .command) && !FlayerKeyRouting.isDriveBrowserChord(keyCode: 18, flags: .option))
    }

    @Test func theNewShortcutIsFree() throws {
        // ⌘⇧N is not in the menus built for 文件 (the item itself carries it) and no classic default is Ctrl+Shift+N.
        let catalog = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Resources/CommandCatalog/commands.json"), encoding: .utf8)
        #expect(!catalog.contains("\"Ctrl+Shift+N\""))
        #expect(!catalog.contains("\"Ctrl+Shift+U\""))
    }

    @Test func theOverlayIsSizedToTheWindowWithinItsBounds() {
        #expect(DriveBrowserOverlaySize.size(in: CGSize(width: 1180, height: 720), inset: 24) == CGSize(width: 1040, height: 672))
        #expect(DriveBrowserOverlaySize.size(in: CGSize(width: 2000, height: 1400), inset: 24) == DriveBrowserOverlaySize.maximum)
        #expect(DriveBrowserOverlaySize.size(in: CGSize(width: 500, height: 300), inset: 24) == DriveBrowserOverlaySize.minimum)
        #expect(DriveBrowserOverlaySize.size(in: CGSize(width: 640, height: 400), inset: 24) == CGSize(width: 600, height: 400))
    }
}

// MARK: - Root page (2.1)

@MainActor @Suite struct DriveBrowserRootTests {
    @Test func groupsComeInTheSpecOrderAndEmptyOnesAreLeftOut() {
        let share = FlayerSMBShare(name: "Media", url: URL(string: "smb://nas.local/media")!)
        let issue = RemoteDriveIssue(message: "QuarkFS 1.1.2 没有运行。请打开 QuarkFS 后重试。")
        let account = MediaServerAccount(kind: .jellyfin, name: "Living room", baseURL: URL(string: "http://jelly.local:8096")!, userName: "u")
        let groups = DriveSourceCatalog.groups(
            driveRows: [.init(id: "quarkfs", title: "Quark", availability: .needsAttention(issue)),
                        .init(id: "webdav:1", title: "Home", availability: .ready),
                        .init(id: "webdav:2", title: "Booting", availability: .ready, isStarting: true)],
            shares: [share], mountedShares: [], volumes: [URL(fileURLWithPath: "/Volumes/Media")], servers: [account])
        #expect(groups.map(\.kind) == [.drives, .shares, .volumes, .servers])
        #expect(groups[0].items.map(\.status) == [.attention("QuarkFS 1.1.2 没有运行。"), .browsable, .starting])
        #expect(groups[1].items.map(\.status) == [.needsConnect])
        let mounted = DriveSourceCatalog.groups(driveRows: [], shares: [share], mountedShares: [share.id], volumes: [], servers: [])
        #expect(mounted.map(\.kind) == [.shares] && mounted[0].items[0].status == .browsable)
        #expect(DriveSourceCatalog.groups(driveRows: [], shares: [], mountedShares: [], volumes: [], servers: []).isEmpty)
        #expect(groups[0].items.map(\.symbol) == ["externaldrive.badge.icloud", "externaldrive.badge.icloud", "externaldrive.badge.icloud"])
        #expect(groups[1].items[0].symbol == "server.rack" && groups[3].items[0].symbol == "play.tv")
    }

    @Test func theFirstSentenceStopsAtTheFirstSentenceEnd() {
        #expect(DriveSourceCatalog.firstSentence("没有运行，请打开后重试。第二句。") == "没有运行，请打开后重试。")
        #expect(DriveSourceCatalog.firstSentence("Not running. Open it.") == "Not running.")
        #expect(DriveSourceCatalog.firstSentence("no end") == "no end")
    }

    @Test func rootIsTheStateWithNoSourceAndNoForm() throws {
        let rig = try Rig()
        #expect(rig.state.isRoot && rig.state.levelTitles.isEmpty)
        rig.state.form = .webdav
        #expect(!rig.state.isRoot && rig.state.levelTitle == FL("添加 WebDAV 服务器"))
        rig.state.goUp()
        #expect(rig.state.isRoot && rig.state.form == nil)
        rig.state.form = .server
        #expect(rig.state.levelTitle == FL("添加 Jellyfin / Emby 服务器"))
        rig.state.openWebDAVForm(pikPak: true)
        #expect(rig.state.levelTitle == "PikPak")
    }

    @Test func idleNotRunningDriveStaysBrowsableAndShowsStartingOnlyWhilePrepareIsInFlight() async throws {
        // Models the live QuarkFSBridge provider shape: installed & not running has availability == .ready and preparingNote != nil.
        final class NotRunningQuarkProvider: RemoteDriveProvider, @unchecked Sendable {
            let id = "quarkfs"
            let displayName = "QuarkFS"
            let rootFolder = RemoteDriveFolder(url: URL(string: "http://127.0.0.1:8686/")!)
            private let lock = NSLock()
            private var running = false
            private var pending: CheckedContinuation<[NetworkShareEntry], Error>?
            var hasPendingList: Bool { lock.withLock { pending != nil } }

            var preparingNote: String? { lock.withLock { running ? nil : "正在启动 QuarkFS…" } }

            func setRunning(_ value: Bool) { lock.withLock { running = value } }

            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        lock.withLock { pending = continuation }
                    }
                } onCancel: {
                    let cont = lock.withLock { () -> CheckedContinuation<[NetworkShareEntry], Error>? in
                        let c = pending; pending = nil; return c
                    }
                    cont?.resume(throwing: CancellationError())
                }
            }

            func finishList(_ result: Result<[NetworkShareEntry], Error>) {
                let cont = lock.withLock { () -> CheckedContinuation<[NetworkShareEntry], Error>? in
                    let c = pending; pending = nil; return c
                }
                cont?.resume(with: result)
            }

            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url) }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.fileDoesNotExist) }
            func ownership(of url: URL) -> Int? { nil }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveStarting-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = NotRunningQuarkProvider()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [provider] })
        let state = NASBrowserState(environment: env, services: .fakes())
        #expect(state.selection == nil && state.isRoot)

        // 1. Idle not-running drive (preparingNote != nil, no prepare in flight) stays browsable — never shows a spinner.
        state.refreshDrives()
        #expect(state.driveRows.count == 1 && !state.driveRows[0].isStarting)
        #expect(DriveSourceCatalog.groups(driveRows: state.driveRows, shares: [], mountedShares: [], volumes: [], servers: []).first?.items.first?.status == .browsable)

        // 2. While a prepare/list is in flight, isStarting is true (survives refreshDrives) and clears when it succeeds.
        state.selectDrive("quarkfs")
        try await yieldUntil { provider.hasPendingList }
        #expect(state.driveRows[0].isStarting && state.driveNote == "正在启动 QuarkFS…")
        state.refreshDrives()
        #expect(state.driveRows[0].isStarting)
        #expect(DriveSourceCatalog.groups(driveRows: state.driveRows, shares: [], mountedShares: [], volumes: [], servers: []).first?.items.first?.status == .starting)
        provider.setRunning(true)
        provider.finishList(.success([]))
        try await yieldUntil { !state.loading }
        #expect(!state.driveRows[0].isStarting && state.driveNote == nil)
        #expect(DriveSourceCatalog.groups(driveRows: state.driveRows, shares: [], mountedShares: [], volumes: [], servers: []).first?.items.first?.status == .browsable)

        // 3. When a prepare fails while the app is still not running (preparingNote still non-nil), isStarting clears back to browsable.
        state.goRoot()
        provider.setRunning(false)
        state.selectDrive("quarkfs")
        try await yieldUntil { provider.hasPendingList }
        #expect(state.driveRows[0].isStarting)
        provider.finishList(.failure(FlayerError(category: .network, message: "not running", detail: "quarkfs.notRunning")))
        try await yieldUntil { !state.loading }
        #expect(provider.preparingNote != nil && !state.driveRows[0].isStarting && state.driveNote == nil)
        #expect(DriveSourceCatalog.groups(driveRows: state.driveRows, shares: [], mountedShares: [], volumes: [], servers: []).first?.items.first?.status == .browsable)

        // 4. Leaving back to root cancels the in-flight prepare and immediately clears isStarting.
        state.goRoot()
        state.selectDrive("quarkfs")
        try await yieldUntil { provider.hasPendingList }
        #expect(state.driveRows[0].isStarting)
        state.goRoot()
        #expect(state.isRoot && !state.driveRows[0].isStarting && state.driveNote == nil)
    }
}

// MARK: - Levels, header, breadcrumb (2.2)

@MainActor @Suite struct DriveBrowserLevelTests {
    @Test func openingASourceAndAFolderThenGoingUpWalksBackToTheRoot() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Season 1", .folder), entry("Ep 1.mkv")]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        #expect(rig.state.levelTitles == ["Home"] && rig.state.parentTitle == FL("NAS 与媒体库"))
        rig.drive.answerNext(.success([entry("Ep 2.mkv", folder: "Season%201/")]))
        rig.state.activate(rig.state.files[0])
        try await yieldUntil { !rig.state.loading }
        #expect(rig.state.levelTitles == ["Home", "Season 1"] && rig.state.parentTitle == "Home")
        rig.drive.answerNext(.success([entry("Season 1", .folder)]))
        rig.state.goUp()
        #expect(rig.state.levelTitles == ["Home"])
        try await yieldUntil { !rig.state.loading }
        rig.state.goUp()
        #expect(rig.state.isRoot && rig.state.files.isEmpty && rig.state.path.isEmpty)
    }

    @Test func aSourceThatCannotListStillNamesItselfAsALevel() throws {
        let rig = try Rig()
        let issue = RemoteDriveIssue(message: "没有运行。")
        rig.state.seedForSnapshot(selection: .drive("quarkfs"), driveRows: [.init(id: "quarkfs", title: "Quark", availability: .needsAttention(issue))], driveIssue: issue)
        #expect(!rig.state.isRoot && rig.state.levelTitle == "Quark" && rig.state.levelTitles == ["Quark"])
        rig.state.goUp()
        #expect(rig.state.isRoot)
    }

    @Test func theBreadcrumbShortensInANarrowWindow() {
        let wide = DriveCrumbs.items(rootTitle: "NAS", path: ["Quark", "动画", "样例剧集", "S01"], compact: false)
        #expect(wide.map(\.title) == ["NAS", "Quark", "动画", "样例剧集", "S01"] && wide.map(\.level) == [-1, 0, 1, 2, 3])
        #expect(wide.last?.isCurrent == true && wide.dropLast().allSatisfy { !$0.isCurrent })
        let compact = DriveCrumbs.items(rootTitle: "NAS", path: ["Quark", "动画", "样例剧集", "S01"], compact: true)
        #expect(compact.map(\.title) == [nil, "样例剧集", "S01"] && compact[0].level == nil)
        #expect(DriveCrumbs.items(rootTitle: "NAS", path: ["Quark"], compact: true).map(\.title) == ["NAS", "Quark"])
        let form = DriveCrumbs.items(rootTitle: "NAS", path: [], formTitle: "Add", compact: false)
        #expect(form.map(\.title) == ["NAS", "Add"] && form[1].level == nil && form[1].isCurrent)
        #expect(DriveCrumbs.items(rootTitle: "NAS", path: [], compact: false)[0].isCurrent)
    }

    @Test func theFilterIsClearedWhenALevelChangesAndByEscape() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Season 1", .folder)]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        rig.state.filter = "sea"
        #expect(rig.state.handleEscape() && rig.state.filter.isEmpty)
        #expect(!rig.state.handleEscape(), "nothing left to clear: the panel closes")
        rig.state.filter = "x"
        rig.state.goRoot()
        #expect(rig.state.filter.isEmpty)
    }

    @Test func filterChangePrunesHiddenSelectionAndEnteringSubfolderClearsFilter() async throws {
        let rig = try Rig()
        let items = [entry("Season 1", .folder), entry("Alpha.mp4"), entry("Beta.mp4")]
        rig.drive.answerNext(.success(items))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        rig.state.selectAll(in: items)
        #expect(rig.state.itemSelection.count == 2)
        rig.state.filter = "alpha"
        #expect(rig.state.itemSelection.ids == [items[1].id], "hidden Beta.mp4 pruned from selection when filter narrows")
        rig.drive.answerNext(.success([]))
        rig.state.activate(items[0])
        #expect(rig.state.filter.isEmpty, "entering a subfolder clears the filter")
        try await yieldUntil { !rig.state.loading }
    }

    @Test func navigatingAwayClearsDisconnectedBannerAndRejectsStaleWatchStates() async throws {
        final class GatedWatchStore: DriveWatchStateStore, @unchecked Sendable {
            private let lock = NSLock()
            private var gates: [CheckedContinuation<[String: DriveWatchState], Never>] = []
            func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
                await withCheckedContinuation { cont in lock.lock(); gates.append(cont); lock.unlock() }
            }
            var waiting: Int { lock.lock(); defer { lock.unlock() }; return gates.count }
            func answerFirst(_ map: [String: DriveWatchState]) {
                lock.lock(); let next = gates.isEmpty ? nil : gates.removeFirst(); lock.unlock()
                next?.resume(returning: map)
            }
            func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult { .init() }
            func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveNavGen-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = GatedDrive()
        let watch = GatedWatchStore()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] })
        let state = NASBrowserState(environment: env, services: DriveBrowserServices(listing: FakeDriveListing(), watch: watch, pictures: FakeDrivePictureService(), lookup: FakeDriveOnlineLookup()))
        state.refreshDrives()

        let folderB = entry("Folder B", .folder)
        let fileA = entry("A.mp4")
        let fileB = entry("B.mp4", folder: "Folder%20B/")
        drive.answerNext(.success([folderB, fileA]))
        state.selectDrive("webdav-home")
        try await yieldUntil { !state.loading && watch.waiting == 1 }
        let staleWatchTask = try #require(state.currentWatchTask)

        // Reload fails -> disconnected banner shows.
        drive.answerNext(.failure(FlayerError(category: .network, message: "offline")))
        state.reload()
        try await yieldUntil { state.disconnected }

        // Navigate into Folder B -> disconnected clears immediately, and stale watch result for Folder A is ignored.
        drive.answerNext(.success([fileB]))
        state.activate(folderB)
        #expect(!state.disconnected, "navigating to a different folder clears disconnected banner")
        try await yieldUntil { !state.loading && watch.waiting == 2 }
        watch.answerFirst([fileA.url.absoluteString: DriveWatchState(watched: true)])
        await staleWatchTask.value
        #expect(state.watchStates[fileA.url.absoluteString] == nil, "stale watch states from folder A must not land in folder B")
        watch.answerFirst([fileB.url.absoluteString: DriveWatchState(watched: true)])
        try await yieldUntil { state.watchStates[fileB.url.absoluteString]?.watched == true }
    }

    @Test func loadingFolderNeverRecordsZeroVideoFactsOnLibraryChange() async throws {
        let rig = try Rig()
        let folderB = entry("Folder B", .folder)
        rig.drive.answerNext(.success([folderB, entry("A.mp4")]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        // Start navigating into Folder B, whose listing is still in flight (files empty, loading true).
        rig.state.activate(folderB)
        #expect(rig.state.loading && rig.state.files.isEmpty)
        rig.state.refreshVisibleWatchStates()
        rig.state.refreshWatchStates()
        #expect(rig.state.folderFacts[folderB.url] == nil, "must not write 0 videos for a folder that is still loading")
        // Even if Folder B fails, no 0-video fact is recorded.
        try await yieldUntil { rig.drive.waiting == 1 }
        rig.drive.answer(.failure(FlayerError(category: .network, message: "offline")))
        try await yieldUntil { !rig.state.loading }
        rig.state.refreshVisibleWatchStates()
        #expect(rig.state.folderFacts[folderB.url] == nil)
    }

    /// A folder that was opened says what it holds: its videos, else its folders, and nothing where it is empty. Never `0 个视频`.
    @Test func aFolderThatWasOpenedNeverSaysZeroVideos() async throws {
        let rig = try Rig()
        let shows = entry("Shows", .folder), one = entry("One", .folder), mixed = entry("Mixed", .folder), empty = entry("Empty", .folder)
        rig.drive.answerNext(.success([shows, one, mixed, empty]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        #expect(rig.state.itemData(for: shows).caption == nil, "nothing is known before it was opened")
        let holds: [(folder: NetworkShareEntry, listing: [NetworkShareEntry], caption: String?)] = [
            (shows, [entry("Show A", .folder), entry("Show B", .folder)], FL("\(2) 个文件夹")),
            (one, [entry("Show A", .folder)], FL("1 个文件夹")),
            (mixed, [entry("Show A", .folder), entry("A.mp4"), entry("B.mp4")], FL("\(2) 个视频")),
            (empty, [], nil),
        ]
        for hold in holds {
            rig.drive.answerNext(.success(hold.listing))
            rig.state.activate(hold.folder)
            try await yieldUntil { !rig.state.loading && rig.state.folderFacts[hold.folder.url] != nil }
            #expect(rig.state.itemData(for: hold.folder).caption == hold.caption)
            rig.drive.answerNext(.success([shows, one, mixed, empty]))
            rig.state.goUp()
            try await yieldUntil { !rig.state.loading && rig.state.files.count == 4 }
        }
    }

    @Test func firstFullWatchBatchIsNeverCancelledByVisibleOnlyRefresh() async throws {
        final class GatedWatchStore: DriveWatchStateStore, @unchecked Sendable {
            private let lock = NSLock()
            private var gates: [(paths: [String], cont: CheckedContinuation<[String: DriveWatchState], Never>)] = []
            private(set) var queries: [[String]] = []
            func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
                await withCheckedContinuation { cont in
                    lock.lock()
                    queries.append(paths)
                    gates.append((paths, cont))
                    lock.unlock()
                }
            }
            var waiting: Int { lock.lock(); defer { lock.unlock() }; return gates.count }
            func answerFirst(_ map: [String: DriveWatchState]) {
                lock.lock(); let next = gates.isEmpty ? nil : gates.removeFirst(); lock.unlock()
                next?.cont.resume(returning: map)
            }
            func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult { .init() }
            func changes() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-FullWatch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = GatedDrive()
        let watch = GatedWatchStore()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] })
        let state = NASBrowserState(environment: env, services: DriveBrowserServices(listing: FakeDriveListing(), watch: watch, pictures: FakeDrivePictureService(), lookup: FakeDriveOnlineLookup()))
        state.refreshDrives()

        let listed = [entry("Ep 1.mkv"), entry("Ep 2.mkv"), entry("Ep 3.mkv")]
        drive.answerNext(.success(listed))
        state.selectDrive("webdav-home")
        try await yieldUntil { !state.loading && watch.waiting == 1 }
        let firstBatchTask = try #require(state.currentWatchTask)
        // Visible-only change notification arrives while the first full watch batch is still in flight.
        state.entryAppeared(listed[0].id)
        state.refreshVisibleWatchStates()
        #expect(!firstBatchTask.isCancelled, "visible-only refresh must not cancel the first full watch batch")
        #expect(watch.queries.count == 1 && watch.queries[0].count == 3)
        // First full batch lands with all 3 files watched; follow-up visible refresh runs right after.
        watch.answerFirst(Dictionary(uniqueKeysWithValues: listed.map { ($0.url.absoluteString, DriveWatchState(watched: true)) }))
        await firstBatchTask.value
        #expect(state.watchState(of: listed[2])?.watched == true, "off-screen file receives its initial batch state")
        try await yieldUntil { watch.waiting == 1 }
        #expect(watch.queries.count == 2 && watch.queries[1] == [listed[0].url.absoluteString])
        watch.answerFirst([listed[0].url.absoluteString: DriveWatchState(watched: true)])
        try await yieldUntil { state.currentWatchTask == nil }
    }

    @Test func visibleWatchRefreshQueriesOnlyVisibleItemsAndSkipsUnchangedAssignments() async throws {
        let rig = try Rig()
        let listed = [entry("Ep 1.mkv"), entry("Ep 2.mkv"), entry("Ep 3.mkv")]
        rig.watch.setRow(DriveWatchState(watched: true), for: listed[0].url.absoluteString)
        rig.drive.answerNext(.success(listed))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.watchStates.isEmpty }
        #expect(rig.watch.queries.count == 1 && rig.watch.queries[0].count == 3, "initial batch covers folder")

        // Only Ep 2 is on screen: subsequent watch change queries only Ep 2.
        rig.state.entryAppeared(listed[1].id)
        rig.watch.setRow(DriveWatchState(position: 120, duration: 1_200), for: listed[1].url.absoluteString)
        rig.state.refreshVisibleWatchStates()
        try await yieldUntil { rig.watch.queries.count == 2 }
        #expect(rig.watch.queries[1] == [listed[1].url.absoluteString], "visible-only refresh queries visible entries")
        try await yieldUntil { rig.state.watchState(of: listed[1])?.position == 120 }
        #expect(rig.state.watchState(of: listed[0])?.watched == true, "off-screen cached watch state preserved")
    }

    @Test func playRemotePushesNetworkMediaOpenPolicyBeforeOpening() async throws {
        final class PlayDrive: RemoteDriveProvider, @unchecked Sendable {
            let id = "webdav-play"
            let displayName = "Play"
            let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [entry("Ep 1.mkv")] }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url, kind: .url, title: "Ep 1") }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.notConnectedToInternet) }
            func ownership(of url: URL) -> Int? { url.host == "drive.example" ? 1 : nil }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DrivePlayPolicy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pictures = FakeDrivePictureService()
        var policyAtOpen: DrivePicturePolicy?
        let drive = PlayDrive()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")),
            open: { _ in policyAtOpen = pictures.appliedPolicies.last },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] })
        let state = NASBrowserState(environment: env, services: .fakes(pictures: pictures))
        state.refreshDrives()
        state.selectDrive("webdav-play")
        try await yieldUntil { !state.loading && state.files.count == 1 }
        state.playQueue(state.files[0], queue: state.files, fromStart: false)
        try await yieldUntil { policyAtOpen != nil }
        #expect(policyAtOpen?.networkMediaOpen == true, "picture service must be paused for network playback before environment.open runs")
    }

    @Test func failedRemoteOpenResetsNetworkMediaOpenPolicyToFalseEvenWithoutBrowserView() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-SessionPolicy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = try PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("q.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite")))
        let session = FlayerSession(controller: coordinator)
        let pictures = FakeDrivePictureService()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: coordinator.playlist, open: { session.open($0) }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let browser = NASBrowserState(environment: env, services: .fakes(pictures: pictures))
        session.driveBrowser = browser
        browser.applyPicturePolicy(DrivePicturePolicy(preferences: FlayerPreferencesStore.shared.value, networkMediaOpen: true))
        #expect(pictures.appliedPolicies.last?.networkMediaOpen == true)
        // A failing open terminates with !hasMedia and pushes networkMediaOpen == false via session.syncDrivePicturePolicy, even with no view mounted.
        let openTask = session.open(.init(source: .url(dir.appendingPathComponent("missing.mp4")), autoplay: false))
        await openTask.value
        #expect(!session.hasMedia)
        #expect(pictures.appliedPolicies.last?.networkMediaOpen == false, "failed open must resume drive picture reads")

        // An asynchronous failure or close observed through model.phase also pushes networkMediaOpen == false with no view mounted.
        browser.applyPicturePolicy(DrivePicturePolicy(preferences: FlayerPreferencesStore.shared.value, networkMediaOpen: true))
        #expect(pictures.appliedPolicies.last?.networkMediaOpen == true)
        session.model.media = FlayerMediaInfo(title: "Remote", sourceURL: URL(string: "https://drive.example/a.mp4"), isLive: false, engine: .mpv, renderer: "Test")
        session.model.phase = .playing
        try await yieldUntil { pictures.appliedPolicies.last?.networkMediaOpen == true }
        session.model.media = nil
        session.model.phase = .failed(FlayerError(category: .network, message: "offline"))
        try await yieldUntil { pictures.appliedPolicies.last?.networkMediaOpen == false }
        await coordinator.shutdown(); coordinator.library.close()
    }
}

// MARK: - Order and filter, summary (2.2, 8)

@MainActor @Suite struct DriveBrowserListingRulesTests {
    @Test func namesSortNaturallyFoldersFirstAndTheOrderCanBeReversed() {
        let entries = [entry("Ep 10.mkv"), entry("Ep 2.mkv"), entry("Z folder", .folder), entry("A folder", .folder), entry("Ep 1.mkv")]
        let up = DriveBrowserOrdering.visible(entries, sort: DriveBrowserSort(), filter: "", showsSubtitles: false)
        #expect(up.map(\.name) == ["A folder", "Z folder", "Ep 1.mkv", "Ep 2.mkv", "Ep 10.mkv"])
        let down = DriveBrowserOrdering.visible(entries, sort: DriveBrowserSort(field: .name, ascending: false), filter: "", showsSubtitles: false)
        #expect(down.map(\.name) == ["Z folder", "A folder", "Ep 10.mkv", "Ep 2.mkv", "Ep 1.mkv"], "folders stay first")
    }

    @Test func sizeAndDateSortsPutUnknownValuesFirstAndTieBreakByName() {
        let old = Date(timeIntervalSince1970: 1_000), new = Date(timeIntervalSince1970: 2_000)
        let entries = [entry("b", size: 20, modified: new), entry("a", size: 20, modified: old), entry("c", size: nil, modified: nil), entry("d", size: 5, modified: new)]
        let bySize = DriveBrowserOrdering.visible(entries, sort: DriveBrowserSort(field: .size), filter: "", showsSubtitles: false)
        #expect(bySize.map(\.name) == ["c", "d", "a", "b"])
        let byDate = DriveBrowserOrdering.visible(entries, sort: DriveBrowserSort(field: .modified, ascending: false), filter: "", showsSubtitles: false)
        #expect(byDate.map(\.name) == ["b", "d", "a", "c"])
    }

    @Test func subtitlesAreHiddenUnlessAskedForAndCounted() {
        let entries = [entry("a.mkv"), entry("a.srt", .subtitle), entry("b.ass", .subtitle)]
        #expect(DriveBrowserOrdering.visible(entries, sort: DriveBrowserSort(), filter: "", showsSubtitles: false).map(\.name) == ["a.mkv"])
        #expect(DriveBrowserOrdering.visible(entries, sort: DriveBrowserSort(), filter: "", showsSubtitles: true).count == 3)
        #expect(DriveBrowserOrdering.subtitleCount(entries) == 2)
    }

    @Test func theFilterIgnoresCaseWidthAndAccents() {
        #expect(DriveBrowserOrdering.matches("Deep Sea S01E03.mkv", filter: "deep SEA"))
        #expect(DriveBrowserOrdering.matches("Deep Sea S01E03.mkv", filter: "ｓ０１ｅ０３"))
        #expect(DriveBrowserOrdering.matches("Café.mkv", filter: "cafe"))
        #expect(DriveBrowserOrdering.matches("anything", filter: "   "))
        #expect(!DriveBrowserOrdering.matches("Deep Sea", filter: "zzz"))
    }

    @Test func theSummaryCountsVideosWatchedInProgressAndFolders() {
        let entries = (1...24).map { entry("Ep \($0).mkv") } + [entry("Extras", .folder), entry("x.srt", .subtitle)]
        let summary = DriveFolderSummary.make(entries: entries) { item in
            switch item.name {
            case "Ep 1.mkv", "Ep 2.mkv", "Ep 3.mkv": return .watched
            case "Ep 4.mkv": return .inProgress
            default: return .unwatched
            }
        }
        #expect(summary == DriveFolderSummary(videos: 24, watched: 3, inProgress: 1, folders: 1))
        #expect(summary.text == FL("\(24) 个视频") + " · " + FL("已看 \(3) 个") + " · " + FL("\(1) 个看到一半") + " · " + FL("1 个文件夹"))
        #expect(DriveFolderSummary(videos: 1, watched: 0, inProgress: 0, folders: 1).text == FL("1 个视频") + " · " + FL("1 个文件夹"))
        #expect(DriveFolderSummary(videos: 0, watched: 0, inProgress: 0, folders: 3).text == FL("\(3) 个文件夹"), "an all-folder listing says only the folders")
        #expect(DriveFolderSummary(videos: 5, watched: 0, inProgress: 0, folders: 0).text == FL("\(5) 个视频"), "parts with 0 are left out")
        #expect(DriveFolderSummary().text == nil)
        FlayerL10n.$override.withValue(.en) {
            #expect(summary.text == "24 videos · 3 watched · 1 in progress · 1 folder")
            #expect(DriveFolderSummary(videos: 1, watched: 0, inProgress: 0, folders: 2).text == "1 video · 2 folders")
        }
        FlayerL10n.$override.withValue(.ru) {
            #expect(DriveFolderSummary(videos: 0, watched: 0, inProgress: 0, folders: 1).text == "1 папка")
            #expect(DriveFolderSummary(videos: 0, watched: 0, inProgress: 0, folders: 2).text == "Папок: 2")
            #expect(DriveFolderSummary(videos: 0, watched: 0, inProgress: 0, folders: 21).text == "Папок: 21")
            #expect(DriveFolderSummary(videos: 3, watched: 0, inProgress: 0, folders: 2).text == "3 видео · папок: 2")
        }
    }

    @Test func theSummaryUsesTheLibraryStatesOfTheListedFiles() async throws {
        let rig = try Rig()
        let listed = [entry("Ep 1.mkv"), entry("Ep 2.mkv"), entry("Ep 3.mkv")]
        rig.watch.setRow(DriveWatchState(watched: true), for: listed[0].url.absoluteString)
        rig.watch.setRow(DriveWatchState(position: 100, duration: 1_400), for: listed[1].url.absoluteString)
        rig.drive.answerNext(.success(listed))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.watchStates.isEmpty }
        let summary = rig.state.summary(of: rig.state.visibleEntries(sort: DriveBrowserSort(), showsSubtitles: false))
        #expect(summary == DriveFolderSummary(videos: 3, watched: 1, inProgress: 1, folders: 0))
    }
}

// MARK: - Folder states (2.6)

@MainActor @Suite struct DriveBrowserFolderStateTests {
    @Test func theListingGoesFromQuietToSkeletonToSlowOnTheInjectedClockAndEndsIdle() async throws {
        let rig = try Rig()
        #expect(rig.state.phase == .idle)
        rig.state.selectDrive("webdav-home")
        #expect(rig.state.loading && rig.state.phase == .quiet, "the first 600 ms show the header only")
        try await yieldUntil { rig.sleeper.pending == 1 }
        #expect(rig.sleeper.requested == [DriveListingPhase.skeletonDelay])
        rig.sleeper.release()
        try await yieldUntil { rig.state.phase == .skeleton }
        try await yieldUntil { rig.sleeper.pending == 1 }
        #expect(rig.sleeper.requested.last == DriveListingPhase.slowDelay)
        #expect(DriveListingPhase.skeletonDelay + DriveListingPhase.slowDelay == .seconds(10), "the slow notice comes 10 s after the start")
        rig.sleeper.release()
        try await yieldUntil { rig.state.phase == .slow }
        try await yieldUntil { rig.drive.waiting == 1 }
        rig.drive.answer(.success([entry("Ep 1.mkv")]))
        try await yieldUntil { !rig.state.loading }
        #expect(rig.state.phase == .idle && rig.state.files.count == 1)
    }

    @Test func aListingThatFinishesInTimeNeverShowsTheSkeleton() async throws {
        let rig = try Rig()
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { rig.drive.waiting == 1 }
        rig.drive.answer(.success([]))
        try await yieldUntil { !rig.state.loading }
        #expect(rig.state.phase == .idle)
        rig.sleeper.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(rig.state.phase == .idle, "a late timer does nothing")
    }

    @Test func goingUpFromASlowListingCancelsIt() async throws {
        let rig = try Rig()
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { rig.drive.waiting == 1 }
        rig.state.goUp()
        #expect(rig.state.isRoot && !rig.state.loading && rig.state.phase == .idle)
    }

    @Test func aConnectionLossKeepsTheLastListingAndRetryClearsIt() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Ep 1.mkv")]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        rig.drive.answerNext(.failure(FlayerError(category: .network, message: "offline")))
        rig.state.reload()
        try await yieldUntil { rig.state.disconnected }
        #expect(rig.state.files.count == 1 && rig.state.error == nil && rig.state.driveIssue == nil)
        rig.drive.answerNext(.success([entry("Ep 1.mkv"), entry("Ep 2.mkv")]))
        rig.state.retry()
        try await yieldUntil { !rig.state.disconnected && rig.state.files.count == 2 }
        #expect(!rig.state.loading)
    }

    @Test func aFailureOnTheFirstListingIsAnErrorNotAConnectionLoss() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.failure(FlayerError(category: .network, message: "offline")))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        #expect(!rig.state.disconnected && rig.state.error != nil)
    }

    @Test func noticesFollowTheSwitchesAndTheSession() {
        #expect(DriveFolderNotices.showsMetered(DrivePictureSessionStatus(isMetered: true)))
        #expect(!DriveFolderNotices.showsMetered(DrivePictureSessionStatus(isMetered: true, meteredReadsAllowed: true)))
        #expect(!DriveFolderNotices.showsMetered(DrivePictureSessionStatus()))
        #expect(DriveFolderNotices.showsHistoryOff(persistHistory: false, acknowledged: false))
        #expect(!DriveFolderNotices.showsHistoryOff(persistHistory: false, acknowledged: true))
        #expect(!DriveFolderNotices.showsHistoryOff(persistHistory: true, acknowledged: false))
        #expect(DriveFolderNotices.isConnectionLoss(FlayerError(category: .network, message: "x")))
        #expect(DriveFolderNotices.isConnectionLoss(FlayerError(category: .timeout, message: "x")))
        #expect(!DriveFolderNotices.isConnectionLoss(FlayerError(category: .fileNotFound, message: "x")))
        #expect(!DriveFolderNotices.isConnectionLoss(URLError(.notConnectedToInternet)))
    }

    @Test func theMeteredNoticeActionReachesThePictureService() throws {
        let rig = try Rig()
        rig.state.allowMeteredReads()
        #expect(rig.pictures.status.meteredReadsAllowed)
    }

    @Test func theHistoryNoticeIsAnsweredPerHost() throws {
        let rig = try Rig()
        #expect(!rig.state.historyNoticeIsAnswered(host: .page) && !rig.state.historyNoticeIsAnswered(host: .overlay))
        rig.state.answerHistoryNotice(host: .page)
        #expect(rig.state.historyNoticeIsAnswered(host: .page) && !rig.state.historyNoticeIsAnswered(host: .overlay))
    }
}

// MARK: - Footnote (2.7)

@MainActor @Suite struct DriveBrowserFootnoteTests {
    @Test func theFootnoteJoinsTheProviderNoteAndTheReadingFigures() {
        let reading = DrivePictureSessionStatus(driveReadsFinished: 4, driveReadsTotal: 12, bytesRead: 9_600_000)
        let bytes = DriveFootnote.bytes(9_600_000)
        #expect(DriveFootnote.text(provider: "note", status: reading, showsDone: false) == "note · " + FL("正在读取画面 \(4)/\(12) · 本次已读取 \(bytes)"))
        #expect(DriveFootnote.text(provider: nil, status: reading, showsDone: false) == FL("正在读取画面 \(4)/\(12) · 本次已读取 \(bytes)"))
        #expect(DriveFootnote.text(provider: "note", status: DrivePictureSessionStatus(), showsDone: false) == "note")
        #expect(DriveFootnote.text(provider: nil, status: DrivePictureSessionStatus(), showsDone: false) == nil)
        #expect(DriveFootnote.text(provider: "", status: DrivePictureSessionStatus(), showsDone: true) == nil)
        let done = DrivePictureSessionStatus(driveReadsFinished: 12, driveReadsTotal: 12, bytesRead: 9_600_000)
        #expect(DriveFootnote.text(provider: nil, status: done, showsDone: true) == FL("已读取 \(12) 个画面，共 \(bytes)"))
        #expect(DriveFootnote.text(provider: nil, status: done, showsDone: false) == nil)
        let paused = DrivePictureSessionStatus(driveReadsFinished: 0, driveReadsTotal: 5, pausedForNetworkPlayback: true)
        #expect(DriveFootnote.text(provider: nil, status: paused, showsDone: false) == FL("播放网络视频时暂停读取画面"))

        let slowUntil = Date(timeIntervalSince1970: 1_800_000_030)
        let slowPaused = DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 5, bytesRead: 2_000_000,
                                                   slowDrivePausedUntil: ["drive-a": slowUntil])
        let slowBytes = DriveFootnote.bytes(2_000_000)
        // whole:F3: shown ONLY on a page of the paused drive, never on other drives or local shares.
        #expect(DriveFootnote.text(provider: nil, status: slowPaused, showsDone: false, driveID: "drive-a")
                == FL("网盘响应很慢，稍后继续读取画面"))
        #expect(DriveFootnote.text(provider: "note", status: slowPaused, showsDone: false, driveID: "drive-a")
                == "note · " + FL("网盘响应很慢，稍后继续读取画面"))
        #expect(DriveFootnote.text(provider: nil, status: slowPaused, showsDone: false, driveID: "drive-b")
                == FL("正在读取画面 \(1)/\(5) · 本次已读取 \(slowBytes)"))
        #expect(DriveFootnote.text(provider: nil, status: slowPaused, showsDone: false, driveID: nil)
                == FL("正在读取画面 \(1)/\(5) · 本次已读取 \(slowBytes)"))
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveFootnote.text(provider: nil, status: slowPaused, showsDone: false, driveID: "drive-a")
                    == "The cloud drive is responding slowly; frame reading will resume later")
        }
        // Network playback pause still takes precedence over slow-drive pause.
        let bothPaused = DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 5,
                                                   pausedForNetworkPlayback: true,
                                                   slowDrivePausedUntil: ["drive-a": slowUntil])
        #expect(DriveFootnote.text(provider: nil, status: bothPaused, showsDone: false, driveID: "drive-a")
                == FL("播放网络视频时暂停读取画面"))
    }

    @Test func slowDrivePauseIsPerDriveAndFinishedFigureAppearsWhenBatchCompletes() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Ep 1.mkv"), entry("Ep 2.mkv")]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        #expect(rig.state.currentFolderRef?.source.driveID == "webdav-home")

        // While paused with waiting requests, footnote shows the slow-drive line on webdav-home only.
        let slowUntil = Date(timeIntervalSince1970: 1_800_000_030)
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 0, driveReadsTotal: 2, bytesRead: 0))
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 2, bytesRead: 1_000,
                                                                 slowDrivePausedUntil: ["webdav-home": slowUntil]))
        #expect(!rig.state.showsReadingDone)
        #expect(DriveFootnote.text(provider: nil, status: rig.state.pictureStatus, showsDone: rig.state.showsReadingDone,
                                   driveID: rig.state.currentFolderRef?.source.driveID)
                == FL("网盘响应很慢，稍后继续读取画面"))
        #expect(DriveFootnote.text(provider: nil, status: rig.state.pictureStatus, showsDone: rig.state.showsReadingDone,
                                   driveID: "other-drive")
                == FL("正在读取画面 \(1)/\(2) · 本次已读取 \(DriveFootnote.bytes(1_000))"))

        // When pause ends, the reading figure returns; when the batch finishes, the finished line appears as usual.
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 2, bytesRead: 1_000))
        #expect(DriveFootnote.text(provider: nil, status: rig.state.pictureStatus, showsDone: rig.state.showsReadingDone,
                                   driveID: rig.state.currentFolderRef?.source.driveID)
                == FL("正在读取画面 \(1)/\(2) · 本次已读取 \(DriveFootnote.bytes(1_000))"))
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 2, driveReadsTotal: 2, bytesRead: 4_000))
        #expect(rig.state.showsReadingDone)
        #expect(DriveFootnote.text(provider: nil, status: rig.state.pictureStatus, showsDone: rig.state.showsReadingDone,
                                   driveID: rig.state.currentFolderRef?.source.driveID)
                == FL("已读取 \(2) 个画面，共 \(DriveFootnote.bytes(4_000))"))
    }

    @Test func theFinishedFigureStaysForSixSecondsOnTheInjectedClock() async throws {
        let rig = try Rig()
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 2, driveReadsTotal: 12, bytesRead: 100))
        #expect(!rig.state.showsReadingDone)
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 12, driveReadsTotal: 12, bytesRead: 900))
        #expect(rig.state.showsReadingDone)
        try await yieldUntil { rig.sleeper.pending == 1 }
        #expect(rig.sleeper.requested == [DriveFootnote.doneDuration] && DriveFootnote.doneDuration == .seconds(6))
        rig.sleeper.release()
        try await yieldUntil { !rig.state.showsReadingDone }
    }

    @Test func newReadingCancelsTheFinishedFigure() async throws {
        let rig = try Rig()
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 1, bytesRead: 5))
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 1, bytesRead: 5))
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 0, driveReadsTotal: 4, bytesRead: 5))
        #expect(!rig.state.showsReadingDone)
    }

    @Test func theFootnoteListsFailureCountsAcrossEveryReasonCombinationAndLocale() {
        let bytes = DriveFootnote.bytes(13_500_000)
        // While reading, the footnote stays unchanged even if failures have accumulated.
        let stillReading = DrivePictureSessionStatus(
            driveReadsFinished: 11, driveReadsTotal: 16, bytesRead: 13_500_000,
            readFailures: DrivePictureFailureCounts(timedOut: 5, noData: 2)
        )
        #expect(DriveFootnote.text(provider: nil, status: stillReading, showsDone: true)
                == FL("正在读取画面 \(11)/\(16) · 本次已读取 \(bytes)"))

        // Zero failures keeps the existing finished line.
        let allOk = DrivePictureSessionStatus(driveReadsFinished: 16, driveReadsTotal: 16, bytesRead: 13_500_000)
        #expect(DriveFootnote.failureSummary(allOk.readFailures) == nil)
        #expect(DriveFootnote.text(provider: nil, status: allOk, showsDone: true) == FL("已读取 \(16) 个画面，共 \(bytes)"))

        // Exact zh-Hans format: 11 videos without a frame (9 timed out, 2 other).
        let mixed = DrivePictureSessionStatus(
            driveReadsFinished: 16, driveReadsTotal: 16, bytesRead: 13_500_000,
            readFailures: DrivePictureFailureCounts(timedOut: 9, other: 2)
        )
        FlayerL10n.$override.withValue(.zhHans) {
            let line = DriveFootnote.text(provider: nil, status: mixed, showsDone: true)
            #expect(line == "画面读取结束 16/16 · 本次读取 \(bytes) · 11 个视频没有读出画面（9 个超时，2 个其他原因）")
            #expect(DriveFootnote.text(provider: nil, status: mixed, showsDone: false) == nil)
        }

        // Every non-empty subset of the four failure buckets (15 combinations) omits zero buckets and stays free of paths/hosts.
        for mask in 1..<16 {
            let t = (mask & 1) != 0 ? 1 : 0
            let n = (mask & 2) != 0 ? 2 : 0
            let b = (mask & 4) != 0 ? 3 : 0
            let o = (mask & 8) != 0 ? 4 : 0
            let counts = DrivePictureFailureCounts(timedOut: t, noData: n, budgetExhausted: b, other: o)
            let status = DrivePictureSessionStatus(driveReadsFinished: 16, driveReadsTotal: 16, bytesRead: 13_500_000, readFailures: counts)
            FlayerL10n.$override.withValue(.zhHans) {
                let text = DriveFootnote.text(provider: nil, status: status, showsDone: true) ?? ""
                #expect(text.contains("\(counts.total) 个视频没有读出画面"))
                #expect(text.contains("\(t) 个超时") == (t > 0))
                #expect(text.contains("\(n) 个无数据") == (n > 0))
                #expect(text.contains("\(b) 个已达读取上限") == (b > 0))
                #expect(text.contains("\(o) 个其他原因") == (o > 0))
                #expect(!text.contains("http") && !text.contains("/Users") && !text.contains(".mkv"))
            }
            if b > 0 {
                FlayerL10n.$override.withValue(.zhHant) {
                    let text = DriveFootnote.text(provider: nil, status: status, showsDone: true) ?? ""
                    #expect(text.contains("\(b) 個已達讀取上限"))
                }
            }
        }

        // Singular and plural forms in English and Russian.
        let one = DrivePictureSessionStatus(
            driveReadsFinished: 4, driveReadsTotal: 4, bytesRead: 1_000_000,
            readFailures: DrivePictureFailureCounts(timedOut: 1)
        )
        let allFour = DrivePictureSessionStatus(
            driveReadsFinished: 16, driveReadsTotal: 16, bytesRead: 13_500_000,
            readFailures: DrivePictureFailureCounts(timedOut: 4, noData: 3, budgetExhausted: 2, other: 2)
        )
        let twentyOne = DrivePictureSessionStatus(
            driveReadsFinished: 25, driveReadsTotal: 25, bytesRead: 13_500_000,
            readFailures: DrivePictureFailureCounts(timedOut: 21)
        )
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveFootnote.failureSummary(one.readFailures) == "1 video had no frame (1 timed out)")
            #expect(DriveFootnote.failureSummary(allFour.readFailures)
                    == "11 videos had no frame (4 timed out, 3 sent no data, 2 hit the read limit, 2 for other reasons)")
            #expect(DriveFootnote.text(provider: nil, status: mixed, showsDone: true)
                    == "Frame reading finished 16/16 · \(bytes) this session · 11 videos had no frame (9 timed out, 2 for other reasons)")
        }
        let oneEach = DrivePictureFailureCounts(timedOut: 1, noData: 1, budgetExhausted: 1, other: 1)
        FlayerL10n.$override.withValue(.de) {
            #expect(DriveFootnote.failureSummary(oneEach)
                    == "4 Videos ohne Bild (1 mit Zeitüberschreitung, 1 ohne Daten, 1 am Leselimit, 1 aus anderen Gründen)")
        }
        FlayerL10n.$override.withValue(.fr) {
            #expect(DriveFootnote.failureSummary(oneEach)
                    == "4 vidéos sans image (1 hors délai, 1 sans données, 1 à la limite de lecture, 1 pour d’autres raisons)")
        }
        FlayerL10n.$override.withValue(.ptBR) {
            #expect(DriveFootnote.failureSummary(oneEach)
                    == "4 vídeos sem quadro (1 com tempo esgotado, 1 sem dados, 1 no limite de leitura, 1 por outros motivos)")
        }
        FlayerL10n.$override.withValue(.ru) {
            #expect(DriveFootnote.failureSummary(one.readFailures) == "Для 1 видео не удалось прочитать кадр (тайм-аут — 1)")
            #expect(DriveFootnote.failureSummary(allFour.readFailures)
                    == "Видео без кадра: 11 (тайм-аут — 4, нет данных — 3, лимит чтения — 2, другие причины — 2)")
            #expect(DriveFootnote.failureSummary(twentyOne.readFailures) == "Видео без кадра: 21 (тайм-аут — 21)")
        }
    }

    @Test func finishedWithFailuresStaysVisibleUntilLeavingFolderOrStartingNewRead() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Sub", .folder), entry("Ep 1.mkv")]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading && rig.state.files.count == 2 }

        let pendingBefore = rig.sleeper.pending
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 2, driveReadsTotal: 16, bytesRead: 100))
        #expect(!rig.state.showsReadingDone)
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(
            driveReadsFinished: 16, driveReadsTotal: 16, bytesRead: 13_500_000,
            readFailures: DrivePictureFailureCounts(timedOut: 9, other: 2)
        ))
        #expect(rig.state.showsReadingDone)
        // Must NOT schedule the 6 s auto-dismiss timer when any read failed.
        await Task.yield()
        #expect(!rig.sleeper.requested.contains(DriveFootnote.doneDuration) && rig.sleeper.pending == pendingBefore)
        #expect(rig.state.showsReadingDone)

        // Starting a new reading clears it.
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(
            driveReadsFinished: 16, driveReadsTotal: 20, bytesRead: 13_500_000,
            readFailures: DrivePictureFailureCounts(timedOut: 9, other: 2)
        ))
        #expect(!rig.state.showsReadingDone)

        // Finish with failures again, then leave the folder -> clears it.
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(
            driveReadsFinished: 20, driveReadsTotal: 20, bytesRead: 14_000_000,
            readFailures: DrivePictureFailureCounts(timedOut: 9, other: 3)
        ))
        #expect(rig.state.showsReadingDone)
        rig.drive.answerNext(.success([]))
        rig.state.activate(rig.state.files[0])
        #expect(!rig.state.showsReadingDone, "leaving the folder clears the persistent failure footnote")
        #expect(rig.pictures.folderBatchResets >= 1)
    }

    @Test func twoFoldersIsolateFailuresRevisitCountsRememberedFailuresAndReadAgainClearsThem() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-TwoFolders-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let drive = GatedDrive()
        let folderA = entry("FolderA", .folder)
        let folderB = entry("FolderB", .folder)
        let aFail1 = entry("a-timeout.mkv", .media, folder: "FolderA/")
        let aFail2 = entry("a-nodata.mkv", .media, folder: "FolderA/")
        let bOk = entry("b-ok.mkv", .media, folder: "FolderB/")

        let retrySucceeded = DriveFakeLock(false)
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let picSleeper = PagePictureSleeper()
        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let pictures = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                switch source.url.lastPathComponent {
                case "a-timeout.mkv":
                    if retrySucceeded.withLock({ $0 }) {
                        return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 2_048)
                    }
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 1_024)
                case "a-nodata.mkv":
                    if retrySucceeded.withLock({ $0 }) {
                        return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 2_048)
                    }
                    return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
                default:
                    return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 2_048)
                }
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await picSleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        pictures.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: NoDriveOnlineLookup())
        )
        let statusTask = Task { await state.followPictureStatus() }
        defer { statusTask.cancel() }

        state.refreshDrives()
        drive.answerNext(.success([folderA, folderB]))
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files.count == 2 }

        // 1. Open Folder A: two videos fail -> expire the 30 s slow-drive pause deterministically -> persistent failure footnote appears.
        drive.answerNext(.success([aFail1, aFail2]))
        state.activate(folderA)
        try await yieldUntil { !state.loading && state.files.count == 2 }
        let aModel1 = try #require(state.pictureModel(for: aFail1, order: 0))
        let aModel2 = try #require(state.pictureModel(for: aFail2, order: 1))
        aModel1.appear(); aModel2.appear()
        await picSleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        picSleeper.fireAll(matching: .seconds(30))
        await picSleeper.waitForExactActiveCount(0, matching: .seconds(30))
        try await yieldUntil {
            aModel1.state.isFinal && aModel2.state.isFinal
                && state.pictureStatus.driveReadsFinished == 2
                && state.showsReadingDone
        }
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1))
        let footnoteA = try #require(DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone))
        #expect(footnoteA.contains(DriveFootnote.failureSummary(state.pictureStatus.readFailures) ?? "missing"))

        // 2. Navigate back to root and open Folder B: Folder A's failures MUST NOT appear on Folder B.
        drive.answerNext(.success([folderA, folderB]))
        state.navigate(to: 0)
        try await yieldUntil { !state.loading && state.files.count == 2 }
        #expect(state.pictureStatus.readFailures.isEmpty && !state.showsReadingDone)

        drive.answerNext(.success([bOk]))
        state.activate(folderB)
        try await yieldUntil { !state.loading && state.files.count == 1 }
        let bModel = try #require(state.pictureModel(for: bOk, order: 0))
        bModel.appear()
        try await yieldUntil { bModel.state.isFinal && state.pictureStatus.driveReadsFinished == 1 }
        #expect(state.pictureStatus.readFailures.isEmpty)
        let footnoteB = DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: true) ?? ""
        #expect(DriveFootnote.failureSummary(state.pictureStatus.readFailures) == nil)
        #expect(!footnoteB.contains("没有读出画面"))

        // 3. Revisit Folder A: remembered failures are counted once at folder listing time (not on scroll) into
        //    both readFailures and finished/total (merge:F3), session bytes still include Folder A + Folder B
        //    (1,024 + 2,048 = 3,072), and footnote omits 0/0.
        drive.answerNext(.success([folderA, folderB]))
        state.navigate(to: 0)
        try await yieldUntil { !state.loading && state.files.count == 2 }
        drive.answerNext(.success([aFail1, aFail2]))
        state.activate(folderA)
        try await yieldUntil { !state.loading && state.files.count == 2 }
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1) && state.showsReadingDone }
        #expect(state.pictureStatus.driveReadsFinished == 2 && state.pictureStatus.driveReadsTotal == 2)
        #expect(state.pictureStatus.bytesRead == 3_072, "session bytes add up across folders")
        let aRevisit1 = try #require(state.pictureModel(for: aFail1, order: 0))
        let aRevisit2 = try #require(state.pictureModel(for: aFail2, order: 1))
        aRevisit1.appear(); aRevisit2.appear()
        // Scrolling back over already-counted tiles must not grow the count.
        aRevisit1.disappear(); aRevisit1.appear()
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1))
        #expect(state.pictureStatus.driveReadsFinished == 2 && state.pictureStatus.driveReadsTotal == 2)
        let revisitFootnote = try #require(DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone))
        #expect(revisitFootnote.contains("2/2"))
        #expect(revisitFootnote.contains(DriveFootnote.failureSummary(state.pictureStatus.readFailures) ?? "missing"))
        #expect(!revisitFootnote.contains("0/0"))

        // 4. Browser remount on a kept folder (e.g. page -> playback -> overlay panel, code:S1):
        //    endBrowserSession wipes counts, while tile models stay; browserDidAppear re-counts them once.
        state.endBrowserSession()
        #expect(state.pictureStatus.readFailures.isEmpty && !state.showsReadingDone && state.pictureStatus.bytesRead == 0)
        state.browserDidAppear()
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1) && state.showsReadingDone }
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1, noData: 1))
        #expect(state.pictureStatus.driveReadsFinished == 2 && state.pictureStatus.driveReadsTotal == 2)
        let remountFootnote = try #require(DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone))
        #expect(remountFootnote.contains("2/2"))
        #expect(remountFootnote.contains(DriveFootnote.failureSummary(state.pictureStatus.readFailures) ?? "missing"))

        // 5. Read failed pictures again and succeed -> stale failure counts clear completely.
        retrySucceeded.withLock { $0 = true }
        state.readFailedPicturesAgain()
        try await yieldUntil {
            if case .picture = aRevisit1.state, case .picture = aRevisit2.state { return true }
            return false
        }
        try await yieldUntil { state.pictureStatus.readFailures.isEmpty && state.pictureStatus.driveReadsFinished == 2 }
        #expect(state.pictureStatus.readFailures.isEmpty)
    }

    @Test func staleFinishedEventFromPreviousFolderDoesNotFlashAfterNavigation() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Sub", .folder), entry("Ep 1.mkv")]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading && rig.state.files.count == 2 }

        // Put an active batch in the service before navigating away.
        let prevFinished = DrivePictureSessionStatus(
            driveReadsFinished: 4, driveReadsTotal: 4, bytesRead: 2_000,
            readFailures: DrivePictureFailureCounts(timedOut: 2)
        )
        rig.pictures.setStatus(prevFinished)
        rig.state.pictureStatusChanged(prevFinished)
        #expect(rig.state.showsReadingDone)

        // Navigate into Sub: resetPictureBatchForNavigation clears showsReadingDone and arms the stale-event guard.
        rig.drive.answerNext(.success([entry("Ep 2.mkv", folder: "Sub/")]))
        rig.state.activate(rig.state.files[0])
        try await yieldUntil { !rig.state.loading && rig.state.files.count == 1 }
        #expect(!rig.state.showsReadingDone)

        // A stale buffered finished event from the previous folder must be dropped instead of flipping showsReadingDone on.
        rig.state.pictureStatusChanged(prevFinished)
        #expect(!rig.state.showsReadingDone && rig.state.pictureStatus.readFailures.isEmpty)

        // Once the reset status arrives, subsequent events for the new folder are processed normally.
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 0, driveReadsTotal: 0, bytesRead: 2_000))
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 0, driveReadsTotal: 1, bytesRead: 2_000))
        rig.state.pictureStatusChanged(DrivePictureSessionStatus(driveReadsFinished: 1, driveReadsTotal: 1, bytesRead: 3_000))
        #expect(rig.state.showsReadingDone && rig.state.pictureStatus.readFailures.isEmpty && rig.state.pictureStatus.bytesRead == 3_000)
    }

    @Test func slowDriveFolderProvisionalTilesCountFinalStatesOnlyAndOnlyFailedTileCarriesChip() async throws {
        // Merge integration test 1 (live:F8 points 1, 2, 4, 5):
        // Folder on a slow drive: tile A reads fine, tile B shows provisional `.generated(.waitedTooLong)` at 30 s
        // and later fails with a timeout, tile C shows provisional at 30 s and later gets its frame ->
        // provisional tiles never count as failed or finished and carry no failure chip; finished footnote counts
        // 3 finished, 1 failure (timed out), and ONLY tile B carries a failure chip.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MergeSlowProvisional-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let picSleeper = PagePictureSleeper()
        let gate = PageReaderGate()
        let drive = GatedDrive(id: "drive-slow", displayName: "SlowDrive", host: "slow.example")
        let folder = entry("Show", .folder, host: drive.host)
        let tileA = entry("a-ok.mkv", .media, folder: "Show/", host: drive.host)
        let tileB = entry("b-timeout.mkv", .media, folder: "Show/", host: drive.host)
        let tileC = entry("c-ok.mkv", .media, folder: "Show/", host: drive.host)

        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let pictures = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                await gate.enter(name)
                if name == "b-timeout.mkv" {
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 1_000)
                }
                return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 2_000)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await picSleeper.sleep($0) },
            queueWaitLimit: .seconds(30)
        )
        pictures.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: NoDriveOnlineLookup())
        )
        let statusTask = Task { await state.followPictureStatus() }
        defer { statusTask.cancel() }

        state.refreshDrives()
        drive.answerNext(.success([folder]))
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files.count == 1 }
        drive.answerNext(.success([tileA, tileB, tileC]))
        state.activate(folder)
        try await yieldUntil { !state.loading && state.files.count == 3 }

        let modelA = try #require(state.pictureModel(for: tileA, order: 0))
        let modelB = try #require(state.pictureModel(for: tileB, order: 1))
        let modelC = try #require(state.pictureModel(for: tileC, order: 2))
        // Start A first so it deterministically holds the 1-per-drive slot while B and C queue behind it.
        modelA.appear()
        await gate.waitStarted("a-ok.mkv")
        modelB.appear(); modelC.appear()
        await pictures.waitForFrameQueuedForTesting(identity: modelB.request.identity)
        await pictures.waitForFrameQueuedForTesting(identity: modelC.request.identity)
        try await yieldUntil { state.pictureStatus.driveReadsTotal == 3 }
        await picSleeper.waitForActiveWaiters(3, matching: .seconds(30))
        gate.release("a-ok.mkv")
        try await yieldUntil {
            if case .picture = modelA.state { return state.pictureStatus.driveReadsFinished == 1 }
            return false
        }
        #expect(DrivePictureChip(state: modelA.state) == nil)

        // Tile B is now running while Tile C is queued; A's wait timer cancelled on completion, leaving B & C armed.
        await gate.waitStarted("b-timeout.mkv")
        await picSleeper.waitForExactActiveCount(2, matching: .seconds(30))
        clock.advance(seconds: 30)
        picSleeper.fireAll(matching: .seconds(30))
        try await yieldUntil {
            modelB.state == .generated(.waitedTooLong) && modelC.state == .generated(.waitedTooLong)
        }
        #expect(DrivePictureChip(state: modelB.state) == nil, "provisional tile B must not carry a failure chip")
        #expect(DrivePictureChip(state: modelC.state) == nil, "provisional tile C must not carry a failure chip")
        #expect(state.pictureStatus.readFailures.isEmpty, "provisional tiles must never count as failures")
        #expect(state.pictureStatus.driveReadsFinished == 1 && state.pictureStatus.driveReadsTotal == 3,
                "provisional tiles must never count as finished")
        #expect(!state.showsReadingDone)

        // Tile B fails with `.timedOut` -> pauses drive-slow for 30 s while Tile C waits; B now carries `.timedOut` chip.
        gate.release("b-timeout.mkv")
        try await yieldUntil {
            modelB.state == .generated(.failed(.timedOut)) && state.pictureStatus.isPausedForSlowDrive(drive.id)
        }
        #expect(DrivePictureChip(state: modelB.state) == .timedOut)
        #expect(DrivePictureChip(state: modelC.state) == nil)
        #expect(!state.showsReadingDone)
        #expect(DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone, driveID: drive.id)
                == FL("网盘响应很慢，稍后继续读取画面"))

        // Expire the 30 s slow-drive pause -> Tile C reads and swaps live from provisional to its real frame!
        await picSleeper.waitForActiveWaiters(1, matching: .seconds(30))
        clock.advance(seconds: 30)
        picSleeper.fireAll(matching: .seconds(30))
        await gate.waitStarted("c-ok.mkv")
        gate.release("c-ok.mkv")
        try await yieldUntil {
            if case .picture = modelC.state {
                return state.pictureStatus.driveReadsFinished == 3 && state.showsReadingDone
            }
            return false
        }

        #expect(state.pictureStatus.driveReadsFinished == 3 && state.pictureStatus.driveReadsTotal == 3)
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1))
        #expect(DrivePictureChip(state: modelA.state) == nil)
        #expect(DrivePictureChip(state: modelB.state) == .timedOut, "only tile B carries a failure chip")
        #expect(DrivePictureChip(state: modelC.state) == nil)

        let bytes = DriveFootnote.bytes(state.pictureStatus.bytesRead)
        FlayerL10n.$override.withValue(.zhHans) {
            let line = DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone, driveID: drive.id)
            #expect(line == "画面读取结束 3/3 · 本次读取 \(bytes) · 1 个视频没有读出画面（1 个超时）")
        }
        FlayerL10n.$override.withValue(.en) {
            let line = DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone, driveID: drive.id)
            #expect(line == "Frame reading finished 3/3 · \(bytes) this session · 1 video had no frame (1 timed out)")
        }

        // Remounting the kept folder must not double-count tile B's failure (live:F8 point 2).
        state.endBrowserSession()
        state.browserDidAppear()
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1) && state.showsReadingDone }
        modelB.appear()
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(timedOut: 1))
    }

    @Test func pausedSlowDriveShowsOnlySlowDriveLineUntilPauseAndLastReadFinish() async throws {
        // Merge integration test 2 (live:F8 point 4):
        // While a folder's drive is paused for being slow with requests waiting, the footnote shows ONLY the
        // slow-drive line (no finished line, no failure sentence yet); after the pause ends and the last read
        // finishes, the footnote switches to the finished line with the failure sentence and stays visible.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MergePausedFootnote-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let picSleeper = PagePictureSleeper()
        let gate = PageReaderGate()
        let drive = GatedDrive(id: "drive-slow-2", displayName: "Slow2", host: "slow2.example")
        let folder = entry("Season1", .folder, host: drive.host)
        let first = entry("ep1-timeout.mkv", .media, folder: "Season1/", host: drive.host)
        let second = entry("ep2-ok.mkv", .media, folder: "Season1/", host: drive.host)

        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let pictures = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                await gate.enter(name)
                if name == "ep1-timeout.mkv" {
                    return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 500)
                }
                return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 1_500)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { try await picSleeper.sleep($0) },
            queueWaitLimit: .seconds(17)
        )
        pictures.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: NoDriveOnlineLookup())
        )
        let statusTask = Task { await state.followPictureStatus() }
        defer { statusTask.cancel() }

        state.refreshDrives()
        drive.answerNext(.success([folder]))
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files.count == 1 }
        drive.answerNext(.success([first, second]))
        state.activate(folder)
        try await yieldUntil { !state.loading && state.files.count == 2 }

        let m1 = try #require(state.pictureModel(for: first, order: 0))
        let m2 = try #require(state.pictureModel(for: second, order: 1))
        m1.appear()
        await gate.waitStarted("ep1-timeout.mkv")
        m2.appear()
        await pictures.waitForFrameQueuedForTesting(identity: m2.request.identity)
        try await yieldUntil { state.pictureStatus.driveReadsTotal == 2 }
        await picSleeper.waitForActiveWaiters(2, matching: .seconds(17))

        // First read times out -> drive pauses for 30 s while ep2 is still queued.
        gate.release("ep1-timeout.mkv")
        await picSleeper.waitForActiveWaiters(1, matching: .seconds(30))
        try await yieldUntil { state.pictureStatus.isPausedForSlowDrive(drive.id) && state.pictureStatus.readFailures.timedOut == 1 }

        #expect(!state.showsReadingDone, "finished line must stay off while drive is paused with waiting requests")
        FlayerL10n.$override.withValue(.zhHans) {
            let pausedLine = DriveFootnote.text(provider: nil, status: state.pictureStatus,
                                                showsDone: state.showsReadingDone, driveID: drive.id) ?? ""
            #expect(pausedLine == "网盘响应很慢，稍后继续读取画面")
            #expect(!pausedLine.contains("没有读出画面") && !pausedLine.contains("画面读取结束"))
            // Even with showsDone forced true, the slow-drive line wins over finished + failure summary.
            #expect(DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: true, driveID: drive.id)
                    == "网盘响应很慢，稍后继续读取画面")
        }

        // Even if ep2 hits its 17 s provisional wait while paused, footnote stays solely the slow-drive line.
        await picSleeper.waitForExactActiveCount(1, matching: .seconds(17))
        clock.advance(seconds: 17)
        picSleeper.fireAll(matching: .seconds(17))
        try await yieldUntil { m2.state == .generated(.waitedTooLong) }
        #expect(DrivePictureChip(state: m2.state) == nil)
        #expect(DriveFootnote.text(provider: nil, status: state.pictureStatus, showsDone: state.showsReadingDone, driveID: drive.id)
                == FL("网盘响应很慢，稍后继续读取画面"))

        // Pause ends -> reading figure resumes for ep2 -> once ep2 finishes, finished line with failure sentence appears!
        clock.advance(seconds: 13)
        picSleeper.fireAll(matching: .seconds(30))
        await gate.waitStarted("ep2-ok.mkv")
        try await yieldUntil { !state.pictureStatus.isPausedForSlowDrive(drive.id) }
        let resumedReading = try #require(DriveFootnote.text(provider: nil, status: state.pictureStatus,
                                                             showsDone: state.showsReadingDone, driveID: drive.id))
        #expect(resumedReading == FL("正在读取画面 \(1)/\(2) · 本次已读取 \(DriveFootnote.bytes(500))"))

        gate.release("ep2-ok.mkv")
        try await yieldUntil {
            if case .picture = m2.state {
                return state.pictureStatus.driveReadsFinished == 2 && state.showsReadingDone
            }
            return false
        }
        FlayerL10n.$override.withValue(.zhHans) {
            let finishedLine = DriveFootnote.text(provider: nil, status: state.pictureStatus,
                                                  showsDone: state.showsReadingDone, driveID: drive.id) ?? ""
            #expect(finishedLine.contains(DriveFootnote.failureSummary(DrivePictureFailureCounts(timedOut: 1)) ?? "missing"))
            #expect(finishedLine == "画面读取结束 2/2 · 本次读取 \(DriveFootnote.bytes(2_000)) · 1 个视频没有读出画面（1 个超时）")
        }
    }

    @Test func otherDrivePageShowsItsOwnFiguresWhileFirstDriveIsPaused() async throws {
        // Merge integration test 3 (live:F8 point 4):
        // Two browser pages sharing one RemoteDrivePictureCoordinator: while drive A is paused with waiting
        // requests (showing the slow-drive line on drive A's page), drive B's page reads independently and
        // displays its own reading and finished figures (and never drive A's slow-drive line).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-MergeTwoDrives-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let picSleeper = PagePictureSleeper()
        let gate = PageReaderGate()
        let coordinator = RemoteDrivePictureCoordinator(clock: { clock.now() }, sleep: { try await picSleeper.sleep($0) })
        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })

        let driveA = GatedDrive(id: "drive-a", displayName: "DriveA", host: "drive-a.example")
        let driveB = GatedDrive(id: "drive-b", displayName: "DriveB", host: "drive-b.example")
        let folderA = entry("FolderA", .folder, host: driveA.host)
        let folderB = entry("FolderB", .folder, host: driveB.host)
        let a1 = entry("a1-timeout.mkv", .media, folder: "FolderA/", host: driveA.host)
        let a2 = entry("a2-wait.mkv", .media, folder: "FolderA/", host: driveA.host)
        let b1 = entry("b1-ok.mkv", .media, folder: "FolderB/", host: driveB.host)
        let b2 = entry("b2-ok.mkv", .media, folder: "FolderB/", host: driveB.host)

        func makePage(drive: GatedDrive) -> (state: NASBrowserState, service: LiveDrivePictureService) {
            let service = LiveDrivePictureService(
                lookup: nil, frameCache: frameCache, driveCoordinator: coordinator,
                meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
                remoteReader: { source, _, _ in
                    let name = source.url.lastPathComponent
                    await gate.enter(name)
                    if name == "a1-timeout.mkv" {
                        return RemotePosterSampleResult(outcome: .none(reason: "timed out", candidates: []), failure: .timedOut, bytesRead: 600)
                    }
                    return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 1_200)
                },
                cachedBytesReader: { _, _ in nil },
                clock: { clock.now() },
                sleep: { try await picSleeper.sleep($0) },
                queueWaitLimit: .seconds(17)
            )
            service.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))
            let env = NASBrowserEnvironment(
                mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("q-\(drive.id).json")),
                open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
                sleep: { if $0 == DriveFootnote.doneDuration { try await picSleeper.sleep($0) } })
            let state = NASBrowserState(
                environment: env,
                services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: service, lookup: NoDriveOnlineLookup())
            )
            return (state, service)
        }

        let pageA = makePage(drive: driveA)
        let pageB = makePage(drive: driveB)
        let taskStatusA = Task { await pageA.state.followPictureStatus() }
        let taskStatusB = Task { await pageB.state.followPictureStatus() }
        defer { taskStatusA.cancel(); taskStatusB.cancel(); picSleeper.fireAll(matching: DriveFootnote.doneDuration) }

        // Open drive A's folder and trigger a 30 s slow-drive pause with a2 waiting.
        pageA.state.refreshDrives()
        driveA.answerNext(.success([folderA]))
        pageA.state.selectDrive(driveA.id)
        try await yieldUntil { !pageA.state.loading && pageA.state.files.count == 1 }
        driveA.answerNext(.success([a1, a2]))
        pageA.state.activate(folderA)
        try await yieldUntil { !pageA.state.loading && pageA.state.files.count == 2 }

        let mA1 = try #require(pageA.state.pictureModel(for: a1, order: 0))
        let mA2 = try #require(pageA.state.pictureModel(for: a2, order: 1))
        mA1.appear()
        await gate.waitStarted("a1-timeout.mkv")
        mA2.appear()
        await pageA.service.waitForFrameQueuedForTesting(identity: mA2.request.identity)
        try await yieldUntil { pageA.state.pictureStatus.driveReadsTotal == 2 }
        gate.release("a1-timeout.mkv")
        await picSleeper.waitForActiveWaiters(1, matching: .seconds(30))
        try await yieldUntil { pageA.state.pictureStatus.isPausedForSlowDrive(driveA.id) }
        #expect(DriveFootnote.text(provider: nil, status: pageA.state.pictureStatus,
                                   showsDone: pageA.state.showsReadingDone, driveID: driveA.id)
                == FL("网盘响应很慢，稍后继续读取画面"))

        // While drive A is paused, open drive B's page: B reads freely and displays its own reading and finished figures!
        pageB.state.refreshDrives()
        driveB.answerNext(.success([folderB]))
        pageB.state.selectDrive(driveB.id)
        try await yieldUntil { !pageB.state.loading && pageB.state.files.count == 1 }
        driveB.answerNext(.success([b1, b2]))
        pageB.state.activate(folderB)
        try await yieldUntil { !pageB.state.loading && pageB.state.files.count == 2 }

        let mB1 = try #require(pageB.state.pictureModel(for: b1, order: 0))
        let mB2 = try #require(pageB.state.pictureModel(for: b2, order: 1))
        mB1.appear()
        await gate.waitStarted("b1-ok.mkv")
        mB2.appear()
        await pageB.service.waitForFrameQueuedForTesting(identity: mB2.request.identity)
        try await yieldUntil { pageB.state.pictureStatus.driveReadsTotal == 2 }
        gate.release("b1-ok.mkv")
        await gate.waitStarted("b2-ok.mkv")
        try await yieldUntil { pageB.state.pictureStatus.driveReadsFinished == 1 }

        #expect(!pageB.state.pictureStatus.isPausedForSlowDrive(driveB.id))
        #expect(DriveFootnote.text(provider: nil, status: pageB.state.pictureStatus,
                                   showsDone: pageB.state.showsReadingDone, driveID: driveB.id)
                == FL("正在读取画面 \(1)/\(2) · 本次已读取 \(DriveFootnote.bytes(1_200))"))

        gate.release("b2-ok.mkv")
        try await yieldUntil { pageB.state.pictureStatus.driveReadsFinished == 2 && pageB.state.showsReadingDone }
        #expect(DriveFootnote.text(provider: nil, status: pageB.state.pictureStatus,
                                   showsDone: pageB.state.showsReadingDone, driveID: driveB.id)
                == FL("已读取 \(2) 个画面，共 \(DriveFootnote.bytes(2_400))"))

        // Meanwhile drive A's page is STILL paused and showing ONLY the slow-drive line.
        #expect(pageA.state.pictureStatus.isPausedForSlowDrive(driveA.id))
        #expect(DriveFootnote.text(provider: nil, status: pageA.state.pictureStatus,
                                   showsDone: pageA.state.showsReadingDone, driveID: driveA.id)
                == FL("网盘响应很慢，稍后继续读取画面"))
    }

    @Test func pageReaderGateRemembersEarlyReleaseAndLetsOneEntryThrough() async throws {
        let gate = PageReaderGate()

        // A release arriving before the reader parks is remembered and consumed by the first entry;
        // a second entry for the same name must still wait until a second release arrives.
        gate.release("ep1.mkv")
        await gate.enter("ep1.mkv")
        #expect(gate.waiterCount(for: "ep1.mkv") == 0)

        let secondEntry = Task {
            await gate.enter("ep1.mkv")
            return true
        }
        try await yieldUntil { gate.waiterCount(for: "ep1.mkv") == 1 }
        #expect(gate.waiterCount(for: "ep1.mkv") == 1)
        gate.release("ep1.mkv")
        #expect(await secondEntry.value)
        #expect(gate.waiterCount(for: "ep1.mkv") == 0)

        // Rapid waitStarted -> release handoffs must never lose a release.
        for round in 0..<100 {
            let name = "handoff-\(round).mkv"
            let reader = Task { await gate.enter(name) }
            await gate.waitStarted(name)
            gate.release(name)
            await reader.value
        }

        // releaseAllAndAutoRelease wakes parked entries and lets subsequent entries pass through.
        let parked = Task { await gate.enter("parked.mkv") }
        try await yieldUntil { gate.waiterCount(for: "parked.mkv") == 1 }
        gate.releaseAllAndAutoRelease()
        await parked.value
        await gate.enter("after-auto.mkv")
    }

    nonisolated fileprivate static func syntheticSample() -> PosterFrameOutcome {
        let pixels = [UInt8](repeating: 0x66, count: 16 * 9 * 3)
        let frame = RGBFrame(width: 16, height: 9, pixels: pixels)!
        let score = FrameScore(meanLuma: 0.5, contrast: 0.25, saturation: 0.4, sharpness: 0.3,
                               dominantBin: 0.1, rejection: nil, value: 0.8)
        return .chosen(PosterFrameChoice(frame: frame, position: 5, score: score, handling: .sdr, candidates: []))
    }
}

// MARK: - Marking a folder

@MainActor @Suite struct DriveBrowserMarkingTests {
    @Test func markingTheFolderMarksItsDirectVideosOnly() async throws {
        let rig = try Rig()
        rig.drive.answerNext(.success([entry("Ep 1.mkv"), entry("Ep 2.mkv"), entry("Extras", .folder), entry("Ep 1.srt", .subtitle)]))
        rig.state.selectDrive("webdav-home")
        try await yieldUntil { !rig.state.loading }
        rig.state.markFolder(watched: true)
        try await yieldUntil { !rig.watch.marks.isEmpty }
        #expect(rig.watch.marks.count == 1 && rig.watch.marks[0].watched)
        #expect(rig.watch.marks[0].paths.sorted() == [entry("Ep 1.mkv"), entry("Ep 2.mkv")].map { $0.url.absoluteString }.sorted())
    }

    @Test func endBrowserSessionEmptiesDecodedPictureCacheAndEndsPictureServiceSession() throws {
        // tog:S4: leaving the browser empties the 48 MB decoded-picture cache alongside pictures.endSession().
        let rig = try Rig()
        let key = PosterImageKey(path: "drive-frame:abc", pixelWidth: 264)
        let img = NSImage(size: NSSize(width: 64, height: 36))
        rig.state.posterCache.insert(img, cost: 64 * 36 * 4, for: key)
        #expect(rig.state.posterCache.image(for: key) != nil)
        rig.state.endBrowserSession()
        #expect(rig.state.posterCache.image(for: key) == nil)
        #expect(rig.pictures.sessionsEnded == 1)
    }

    @Test func tilesSourcesBreadcrumbsAndDetailSanitiseOverridesKeepMultiScriptAndNeverBecomeEmpty() throws {
        // priv:N2 / behaviour:F2-F4: bidi overrides/embeddings/isolates and C0/C1/DEL controls are stripped,
        // LRM/RLM/ALM/ZWJ/ZWNJ stay intact for Arabic, Hebrew, Devanagari and emoji names, detail file rows are
        // sanitised the same way, and names reduced to empty fall back to the localized placeholder.
        let evilName = "Clip\u{202E}gpj.mkv\u{2066}\u{0007}\nExtra"
        let item = DriveItemData.make(entry: entry(evilName), episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        #expect(item.title == "Clipgpj.mkv Extra")
        #expect(item.displayFileName == "Clipgpj.mkv Extra")
        #expect(!item.displayFileName.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x2066 || $0.value == 0x07 || $0.value == 0x0A })

        let groups = DriveSourceCatalog.groups(
            driveRows: [.init(id: "d1", title: "Home\u{202E}Drive\u{001B}", availability: .ready)],
            shares: [], mountedShares: [], volumes: [], servers: [])
        #expect(groups.first?.items.first?.title == "HomeDrive")
        let crumbs = DriveCrumbs.items(rootTitle: "Root", path: ["Folder\u{202E}One\u{0008}"], compact: false)
        #expect(crumbs.last?.title == "FolderOne")

        // Detail page file rows, display title, drive name and folder title are sanitised too.
        let detailEntry = entry("Film\u{202E}4pm.mkv\u{2066}")
        let detailInput = DriveTitleDetailSource.Input(
            driveName: "Drive\u{202E}Name", folderNames: ["Folder\u{202E}1"], entries: [detailEntry], clicked: detailEntry,
            stableURL: { $0.url }, watch: { _ in nil })
        let detailOutput = try #require(DriveTitleDetailSource.make(detailInput))
        #expect(detailOutput.driveName == "DriveName")
        #expect(detailOutput.folderTitle == "Folder1")
        #expect(detailOutput.local.files.first?.title == "Film4pm.mkv")

        // Positive multi-script preservation: Arabic (ALM/RLM), Hebrew (LRM), Devanagari (ZWNJ) and ZWJ emoji pass unchanged.
        let multiScript = [
            "فيلم \u{061C}العربي \u{200F}(2024)",
            "סרט \u{200E}עברי",
            "फ़िल्म\u{200C}हिन्दी",
            "👨‍👩‍👧‍👦 Family 🏳️‍🌈",
        ]
        for name in multiScript {
            #expect(FlayerDisplayText.sanitized(name) == name, "must preserve real multi-script marks/joiners: \(name)")
            #expect(FlayerDisplayText.displayName(name) == name)
        }

        // Names consisting only of stripped scalars or invisible marks never turn empty: localized placeholder is shown.
        let blankEntry = entry("\u{202E}\u{2066}\u{0007}\n")
        let blankItem = DriveItemData.make(entry: blankEntry, episode: nil, episodeTitle: nil, watch: nil, folder: nil)
        #expect(blankItem.title == FL("未命名"))
        #expect(blankItem.displayFileName == FL("未命名"))
        #expect(FlayerDisplayText.displayName("\u{200E}\u{200F}\u{061C}\u{200B}\u{200C}\u{200D} ") == FL("未命名"))
        let blankDetailInput = DriveTitleDetailSource.Input(
            driveName: "\u{202E}", folderNames: ["\u{2066}"], entries: [blankEntry], clicked: blankEntry,
            stableURL: { $0.url }, watch: { _ in nil })
        let blankDetail = try #require(DriveTitleDetailSource.make(blankDetailInput))
        #expect(blankDetail.local.displayTitle == FL("未命名"))
        #expect(blankDetail.local.files.first?.title == FL("未命名"))
    }

    @Test func browserOnlineNoticeIsHiddenWhilePlayHistoryIsOff() {
        // Avoid showing the online-matching consent banner alongside the history-off notice inside NAS & Media Library.
        #expect(DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: true, persistHistory: true))
        #expect(!DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: true, persistHistory: false))
        #expect(!DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: false, persistHistory: true))
        #expect(!DriveFolderNotices.showsOnlineNotice(showsOnlinePosterNotice: false, persistHistory: false))
    }

    @Test func rowTitleReserveCachesTitleMeasurementsAcrossLiveResizeAndUpdatesWhenOrderChanges() throws {
        // look:F1 + t25-fix2:S2: per-row title reserves measure titles ONCE per folder/order and reuse the cached
        // single-line widths across live window-resize widths & column counts without re-measuring per frame.
        let rig = try Rig()
        let entries = (1...12).map { idx in entry(String(format: "Deep Sea S01E%02d.mkv", idx)) }
        let titles: [Int: String] = [
            1: "Arrival", 2: "Low Light", 3: "Watch", 4: "Pressure",
            5: "Signal", 6: "Drift", 7: "Current", 8: "Surface",
            9: "Low Tide", 10: "Instruments Down", 11: "Open Water", 12: "Return",
        ]
        rig.state.seedForSnapshot(
            selection: .drive("webdav-home"),
            path: [.init(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!))),
                   .init(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/dav/Shows/Deep%20Sea/")!)))],
            files: entries,
            episodeTitles: titles
        )
        FlayerL10n.$override.withValue(.en) {
            let visible = rig.state.visibleEntries(sort: DriveBrowserSort(field: .name, ascending: true), showsSubtitles: false)
            let w1 = DriveGridMetrics.tileTitleWidth(viewportWidth: 1180 - 216, margin: 32)
            let rowsAt4Cols = rig.state.rowReservesSecondTitleLine(for: visible, columns: 4, tileTitleWidth: w1, textScale: 1)
            #expect(rowsAt4Cols == [false, false, true])
            #expect(rig.state.titleWidthMeasureCountForTesting == 1)

            // Simulate live window resize frames across several widths and column counts: zero extra title measurements.
            let rowsAt3Cols = rig.state.rowReservesSecondTitleLine(for: visible, columns: 3, tileTitleWidth: w1 - 12, textScale: 1)
            #expect(rowsAt3Cols == [false, false, false, true])
            _ = rig.state.rowReservesSecondTitleLine(for: visible, columns: 4, tileTitleWidth: w1 - 6, textScale: 1)
            _ = rig.state.rowReservesSecondTitleLine(for: visible, columns: 4, tileTitleWidth: w1 + 20, textScale: 1)
            #expect(rig.state.titleWidthMeasureCountForTesting == 1, "live resize must not re-measure titles")

            // Reversing sort order moves Episode 10 from row 2 to row 0 (index 2 of 12).
            let descending = rig.state.visibleEntries(sort: DriveBrowserSort(field: .name, ascending: false), showsSubtitles: false)
            let rowsDescending = rig.state.rowReservesSecondTitleLine(for: descending, columns: 4, tileTitleWidth: w1, textScale: 1)
            #expect(rowsDescending == [true, false, false])
        }
    }

    @Test func seedForSnapshotEvaluatesSlowDrivePauseAgainstNewSelectionAndPath() throws {
        // merge:F2: seedForSnapshot must compute slowPausedHere after assigning selection and path so the
        // default showsReadingDone reflects the newly seeded drive rather than the previous one.
        let rig = try Rig()
        let pausedStatus = DrivePictureSessionStatus(
            driveReadsFinished: 1, driveReadsTotal: 1, bytesRead: 512,
            slowDrivePausedUntil: ["drive-b": Date(timeIntervalSince1970: 1_800_000_030)],
            readFailures: DrivePictureFailureCounts(timedOut: 1)
        )
        // First seed on drive-a (not paused).
        rig.state.seedForSnapshot(
            selection: .drive("drive-a"),
            path: [.init(title: "Drive A", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/a/")!)))],
            pictureStatus: DrivePictureSessionStatus()
        )
        // Second seed switches to drive-b (which IS paused in pausedStatus) with default showsReadingDone == nil.
        rig.state.seedForSnapshot(
            selection: .drive("drive-b"),
            path: [.init(title: "Drive B", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/b/")!)))],
            pictureStatus: pausedStatus
        )
        #expect(!rig.state.showsReadingDone, "drive-b is paused, so default showsReadingDone must be false")

        // Switching back to drive-a (not paused in pausedStatus) with failures defaults showsReadingDone to true.
        rig.state.seedForSnapshot(
            selection: .drive("drive-a"),
            path: [.init(title: "Drive A", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/a/")!)))],
            pictureStatus: pausedStatus
        )
        #expect(rig.state.showsReadingDone, "drive-a is not paused, so default showsReadingDone must be true")
    }

    @Test func detailReadAgainResetsListTileAndDoesNotRecountStaleFailureOnReturn() async throws {
        // t25-fix2:S1: single-file "read again" from the detail page must reset the list's tile model and clear
        // failedPictureIDs so returning to the folder neither re-counts the stale failure nor shows a stale chip.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DetailReadAgain-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let drive = GatedDrive()
        let failEntry1 = entry("ep1-fail.mkv")
        let okEntry = entry("ep2-ok.mkv")
        let failEntry3 = entry("ep3-fail2.mkv")
        let outcomes = DriveFakeLock<[String: PosterFrameFailure?]>([
            "ep1-fail.mkv": .noData,
            "ep3-fail2.mkv": .noData,
        ])
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let pictures = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                if let fail = outcomes.withLock({ $0[name] ?? nil }) {
                    return RemotePosterSampleResult(outcome: .none(reason: "failed", candidates: []), failure: fail, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 1_024)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { _ in },
            queueWaitLimit: .seconds(17)
        )
        pictures.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: NoDriveOnlineLookup())
        )
        let statusTask = Task { await state.followPictureStatus() }
        defer { statusTask.cancel() }

        state.refreshDrives()
        drive.answerNext(.success([failEntry1, okEntry, failEntry3]))
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files.count == 3 }

        let failTile1 = try #require(state.pictureModel(for: failEntry1, order: 0))
        let okTile = try #require(state.pictureModel(for: okEntry, order: 1))
        let failTile3 = try #require(state.pictureModel(for: failEntry3, order: 2))
        failTile1.appear(); okTile.appear(); failTile3.appear()
        try await yieldUntil {
            failTile1.state == .noData && okTile.state.isFinal && failTile3.state == .noData
                && state.pictureStatus.readFailures == DrivePictureFailureCounts(noData: 2)
        }
        #expect(state.failedPictures == 2)
        #expect(state.pictureStatus.driveReadsFinished == 3 && state.pictureStatus.driveReadsTotal == 3)

        // 1. Leave ep1 off-screen, open detail for ep1, and issue detail "read again" while retry succeeds.
        failTile1.disappear()
        state.showDetail(failEntry1)
        let binding1 = try #require(state.detail?.binding)
        let file1 = try #require(binding1.local.playbackFile)

        outcomes.withLock { $0["ep1-fail.mkv"] = nil }
        binding1.readAgain(file1)
        #expect(!failTile1.hasFailed && state.failedPictures == 1, "detail readAgain must reset the list tile and decrement failedPictures")
        let detailFrame = await binding1.frame(file1)
        #expect(detailFrame.image != nil && !detailFrame.noData)

        // Return to the list and redisplay ep1: count must reflect only ep3 (ep1 is NOT re-counted) and chip is gone.
        state.closeDetail()
        failTile1.appear()
        try await yieldUntil {
            if case .picture = failTile1.state { return true }
            return false
        }
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(noData: 1) }
        #expect(DrivePictureChip(state: failTile1.state) == nil)
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(noData: 1))
        #expect(state.pictureStatus.driveReadsFinished == 3 && state.pictureStatus.driveReadsTotal == 3)

        // 2. Detail "read again" on ep3 where the re-read ends in a DIFFERENT failure (.budgetExhausted):
        //    returning tile shows the new failure count and chip, not the old .noData.
        outcomes.withLock { $0["ep3-fail2.mkv"] = .budgetExhausted }
        failTile3.disappear()
        state.showDetail(failEntry3)
        let binding3 = try #require(state.detail?.binding)
        let file3 = try #require(binding3.local.playbackFile)
        binding3.readAgain(file3)
        #expect(!failTile3.hasFailed && state.failedPictures == 0)
        _ = await binding3.frame(file3)
        state.closeDetail()
        failTile3.appear()
        try await yieldUntil { failTile3.state == .generated(.failed(.budgetExhausted)) }
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(budgetExhausted: 1) }
        #expect(DrivePictureChip(state: failTile3.state) == .budgetExhausted)
        #expect(state.pictureStatus.readFailures == DrivePictureFailureCounts(budgetExhausted: 1))
    }

    @Test func folderReadAgainCoversOffScreenCountedFailuresAndRestartsFigures() async throws {
        // t25-fix2:S3: in a folder longer than the visible tiles, remembered failures of off-screen files (no tile model)
        // are counted in the footnote, enable "read again", and are cleared & restarted by readFailedPicturesAgain().
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-OffscreenRetry-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let drive = GatedDrive()
        let folderA = entry("LongFolder", .folder)
        let folderVideos = (1...25).map { entry(String(format: "ep%02d.mkv", $0), .media, folder: "LongFolder/") }
        let failMode = DriveFakeLock(true)
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: 1_800_000_000))
        let frameCache = DriveFrameCache(directory: dir.appendingPathComponent("drive-frames", isDirectory: true),
                                         clock: { clock.now() })
        let pictures = LiveDrivePictureService(
            lookup: nil, frameCache: frameCache,
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            remoteReader: { source, _, _ in
                let name = source.url.lastPathComponent
                if failMode.withLock({ $0 }), (name == "ep02.mkv" || name == "ep20.mkv" || name == "ep21.mkv") {
                    return RemotePosterSampleResult(outcome: .none(reason: "no data", candidates: []), failure: .noData, bytesRead: 0)
                }
                return RemotePosterSampleResult(outcome: DriveBrowserFootnoteTests.syntheticSample(), failure: nil, bytesRead: 512)
            },
            cachedBytesReader: { _, _ in nil },
            clock: { clock.now() },
            sleep: { _ in },
            queueWaitLimit: .seconds(17)
        )
        pictures.apply(DrivePicturePolicy(persistHistory: true, onlineMatching: false))

        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in }, openItem: { _, _ in },
            loadSubtitle: { _ in }, makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: pictures, lookup: NoDriveOnlineLookup())
        )
        let statusTask = Task { await state.followPictureStatus() }
        defer { statusTask.cancel() }

        state.refreshDrives()
        drive.answerNext(.success([folderA]))
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files.count == 1 }

        // Visit 1: user scrolled through ep02, ep20, ep21 and all three failed with .noData.
        drive.answerNext(.success(folderVideos))
        state.activate(folderA)
        try await yieldUntil { !state.loading && state.files.count == 25 }
        let m2 = try #require(state.pictureModel(for: folderVideos[1], order: 1))
        let m20 = try #require(state.pictureModel(for: folderVideos[19], order: 19))
        let m21 = try #require(state.pictureModel(for: folderVideos[20], order: 20))
        m2.appear(); m20.appear(); m21.appear()
        try await yieldUntil { m2.state == .noData && m20.state == .noData && m21.state == .noData }
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(noData: 3) }

        // Leave and revisit LongFolder: listing recounts all 3 remembered failures before any tile model exists.
        drive.answerNext(.success([folderA]))
        state.navigate(to: 0)
        try await yieldUntil { !state.loading && state.files.count == 1 }
        drive.answerNext(.success(folderVideos))
        state.activate(folderA)
        try await yieldUntil { !state.loading && state.files.count == 25 }
        try await yieldUntil { state.pictureStatus.readFailures == DrivePictureFailureCounts(noData: 3) && state.showsReadingDone }

        // Only ep01 and ep02 are visible (ep20 and ep21 are off-screen with NO tile models).
        // Even before ep02 builds a model, hasFailedPicturesToRetry is true so the menu shows "read again".
        #expect(state.failedPictures == 0 && state.hasFailedPicturesToRetry)
        let visibleEp2 = try #require(state.pictureModel(for: folderVideos[1], order: 1))
        visibleEp2.appear()
        try await yieldUntil { visibleEp2.state == .noData && state.failedPictures == 1 }

        // Folder-wide "read again" must cover ep02 AND off-screen ep20, ep21 -> coveredAllCountedFailures is true,
        // figures restart (not stuck at 3/3), and ep20/ep21 read fresh when later scrolled into view!
        failMode.withLock { $0 = false }
        state.readFailedPicturesAgain()
        #expect(pictures.countedFailureCacheKeys.isEmpty, "all counted failures including off-screen files must be cleared")
        try await yieldUntil {
            if case .picture = visibleEp2.state { return true }
            return false
        }
        try await yieldUntil { state.pictureStatus.readFailures.isEmpty && state.pictureStatus.driveReadsFinished == 1 && state.pictureStatus.driveReadsTotal == 1 }

        // Scroll down to ep20 and ep21: their remembered failures were cleared so they read fresh frames now!
        let scrolledEp20 = try #require(state.pictureModel(for: folderVideos[19], order: 19))
        let scrolledEp21 = try #require(state.pictureModel(for: folderVideos[20], order: 20))
        scrolledEp20.appear(); scrolledEp21.appear()
        try await yieldUntil {
            if case .picture = scrolledEp20.state, case .picture = scrolledEp21.state { return true }
            return false
        }
        try await yieldUntil { state.pictureStatus.driveReadsFinished == 3 && state.pictureStatus.driveReadsTotal == 3 }
        #expect(state.pictureStatus.readFailures.isEmpty)
    }
}

// URL drives row identity, not image lifetime. These tests refresh the same remote folder;
// there is no navigation, network, re-login, cache purge or change of playback/history URL.
@MainActor @Suite struct DriveSameURLRefreshTests {
    private func video(_ name: String = "Harbor.2020.mkv", helper: String = "one",
                       tag: String? = "v1", modified: TimeInterval = 100) -> NetworkShareEntry {
        var result = entry(name, modified: Date(timeIntervalSince1970: modified))
        result.helperFrameScope = .verified(helper)
        result.etag = tag
        return result
    }

    private func identity(_ item: NetworkShareEntry, in rig: Rig) throws -> DriveFileIdentity {
        let folder = DriveFolderRef(source: .remote(driveID: rig.drive.id), url: rig.drive.rootFolder.url)
        return try #require(rig.state.services?.listing.identity(for: item, in: folder))
    }

    private func list(_ items: [NetworkShareEntry], in rig: Rig, first: Bool = false) async throws {
        rig.drive.answerNext(.success(items))
        if first { rig.state.selectDrive(rig.drive.id) } else { rig.state.reload() }
        try await yieldUntil { !rig.state.loading && rig.state.files == items }
    }

    @Test(arguments: ["helper", "etag", "modified", "listing", "unchanged"])
    func refreshRetainsTheRowButVersionsItsPictureAndInspector(_ change: String) async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        let state = rig.state
        let original = video(tag: change == "modified" ? nil : "v1")
        var next = video(helper: change == "helper" ? "two" : "one",
                         tag: change == "etag" ? "v2" : original.etag, modified: change == "modified" ? 200 : 100)
        if change == "listing" { next.helperFrameScope = .listing(UUID()) }
        let other = video("Separate.2021.mkv")
        let firstID = try identity(original, in: rig)
        let nextID = try identity(next, in: rig)
        let before = DrivePictureState.picture(DriveFakePictures.picture(.driveFrame, seed: "first"))
        let after = DrivePictureState.picture(DriveFakePictures.picture(.driveFrame, seed: "second"))
        let unchanged = change == "unchanged"
        #expect((firstID.cacheKey == nextID.cacheKey) == unchanged)
        rig.pictures.script(before, for: firstID)
        if !unchanged { rig.pictures.script(after, for: nextID) }
        try await list([original, other], in: rig, first: true)
        let oldTile = try #require(state.pictureModel(for: original, order: 0))
        let neighbor = try #require(state.pictureModel(for: other, order: 1))
        state.showDetail(original)
        let oldLevel = try #require(state.detail)
        state.selectAll(in: state.files)
        state.setFocusedID(original.id)
        state.entryAppeared(original.id)
        let generation = state.navigationGeneration
        let path = state.libraryPath(of: original)
        let initialRequests = rig.pictures.requests.count

        try await list([next, other], in: rig)
        let tile = try #require(state.pictureModel(for: next, order: 0))
        let level = try #require(state.detail)
        #expect((tile === oldTile) == unchanged)
        #expect((level.binding === oldLevel.binding) == unchanged)
        #expect(level.entry == next && level.binding.entries.values.contains(next))
        #expect(tile.request.identity.cacheKey == nextID.cacheKey)
        #expect(tile.state == (unchanged ? before : after))
        #expect(state.pictureModel(for: original, order: 0) === tile, "an old lazy row cannot roll back the model")
        #expect(state.pictureModel(for: other, order: 1) === neighbor)
        #expect(state.navigationGeneration == generation && state.libraryPath(of: next) == path)
        #expect(state.visibleEntryIDs.contains(next.id) && state.focusedID == next.id)
        #expect(state.itemSelection.ids == [next.id, other.id])
        #expect(rig.pictures.requests.count == initialRequests)
    }

    @Test func connectionLossRetainsOldRowsThenRecountsOnlySurvivingFailures() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        let first = video(), hidden = video("Hidden.mkv"), kept = video("Kept.mkv")
        let firstID = try identity(first, in: rig)
        let hiddenID = try identity(hidden, in: rig)
        let keptID = try identity(kept, in: rig)
        for id in [firstID, hiddenID, keptID] { rig.pictures.script(.noData, for: id) }
        try await list([first, hidden, kept], in: rig, first: true)
        let old = try #require(rig.state.pictureModel(for: first, order: 0))
        old.appear(); old.disappear()
        rig.state.showDetail(first)
        let binding = try #require(rig.state.detail?.binding)
        #expect(rig.pictures.countedFailureCacheKeys.count == 3 && rig.state.failedPictures == 1)
        rig.drive.answerNext(.failure(FlayerError(category: .network, message: "offline")))
        rig.state.reload()
        try await yieldUntil { !rig.state.loading && rig.state.disconnected }
        #expect(rig.state.files == [first, hidden, kept] && rig.state.detail?.binding === binding)
        #expect(rig.state.pictureModel(for: first, order: 0) === old)
        #expect(rig.pictures.countedFailureCacheKeys.count == 3)

        let replacement = video(tag: "v2")
        try await list([replacement, kept], in: rig)
        #expect(!rig.state.disconnected && rig.state.failedPictures == 0)
        #expect(rig.pictures.countedFailureCacheKeys == [keptID.cacheKey])
        #expect(rig.pictures.readAgainCalls.isEmpty)
        #expect(rig.state.pictureModel(for: replacement, order: 0) !== old)
        #expect(rig.state.pictureModel(for: hidden, order: 1) == nil)
    }

    @Test func removedThenReaddedWithSameKeyCannotBeUpdatedByRetiredTile() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        defer { rig.sleeper.release() }
        let file = video(), id = try identity(file, in: rig)
        rig.pictures.script(.loading, for: id)
        try await list([file], in: rig, first: true)
        let retired = try #require(rig.state.pictureModel(for: file, order: 0))
        retired.appear()
        // The same manual clock also drives the folder skeleton delay.
        try await yieldUntil { rig.sleeper.requested.contains(DriveTilePicture.visibleDelay) }
        rig.sleeper.release()
        try await yieldUntil { rig.pictures.requests.count == 1 }
        rig.state.showDetail(file)
        try await list([], in: rig)
        try await yieldUntil { rig.pictures.dropped.contains(id) }
        #expect(rig.state.detail == nil && !retired.isRunning)

        let replacement = DrivePictureState.picture(DriveFakePictures.picture(.driveFrame, seed: "new lifetime"))
        rig.pictures.script(replacement, for: id)
        try await list([file], in: rig)
        let current = try #require(rig.state.pictureModel(for: file, order: 0))
        #expect(current !== retired && current.request.identity.cacheKey == retired.request.identity.cacheKey)
        retired.appear() // SwiftUI may still deliver an appearance for a captured pre-refresh row.
        #expect(!retired.isRunning)
        rig.pictures.resolve(id, with: .noData)
        rig.sleeper.release()
        #expect(current.state == replacement && rig.state.failedPictures == 0)
        #expect(rig.state.pictureModel(for: file, order: 0) === current)
        #expect(rig.pictures.requests.count == 1)
    }

    @Test func aRetiredDetailCannotResetTheNewTileEvenWhenItsImageKeyIsReused() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        let file = video(), id = try identity(file, in: rig)
        rig.pictures.script(.noData, for: id)
        try await list([file], in: rig, first: true)
        rig.state.showDetail(file)
        let old = try #require(rig.state.detail?.binding)
        let oldFile = try #require(old.local.playbackFile)
        try await list([], in: rig)
        try await list([file], in: rig)
        rig.state.showDetail(file)
        let tile = try #require(rig.state.pictureModel(for: file, order: 0))
        #expect(tile.hasFailed && rig.state.failedPictures == 1)

        old.readAgain(oldFile)
        #expect(rig.pictures.readAgainCalls.isEmpty)
        #expect(tile.hasFailed && rig.state.failedPictures == 1)
        let current = try #require(rig.state.detail?.binding)
        let currentFile = try #require(current.local.playbackFile)
        current.readAgain(currentFile)
        #expect(rig.pictures.readAgainCalls == [[id]])
        #expect(!tile.hasFailed && rig.state.failedPictures == 0)
    }

    @Test func anOffscreenProvisionalTileAdoptsTheFinalFailureWithoutANewRequest() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        defer { rig.sleeper.release() }
        let file = video(), id = try identity(file, in: rig)
        rig.pictures.script(.loading, for: id)
        try await list([file], in: rig, first: true)
        let tile = try #require(rig.state.pictureModel(for: file, order: 0))
        tile.appear()
        // The same manual clock also drives the folder skeleton delay.
        try await yieldUntil { rig.sleeper.requested.contains(DriveTilePicture.visibleDelay) }
        rig.sleeper.release()
        try await yieldUntil { rig.pictures.requests.count == 1 }
        rig.pictures.yieldProvisional(.generated(.waitedTooLong), for: id)
        try await yieldUntil { tile.state == .generated(.waitedTooLong) }
        tile.disappear()
        try await yieldUntil { rig.pictures.dropped.contains(id) }
        rig.pictures.resolve(id, with: .noData)
        tile.appear()
        #expect(tile.hasFailed && rig.state.failedPictures == 1)
        #expect(rig.pictures.requests.count == 1)
        tile.disappear()
    }

    @Test func largeFolderRefreshKeepsVisibleRowsAndOnlyRerunsSortOnRelevantChanges() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        let state = rig.state
        let sort = DriveBrowserSort(field: .modified)
        var rows = (0..<512).map { video("Clip\($0).mkv", modified: TimeInterval(1_000 + $0)) }
        try await list(rows, in: rig, first: true)
        await state.arrange(sort: sort, showsSubtitles: false)
        let priorRevision = state.arrangedRevision
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).count == rows.count)

        rows[256].etag = "new"
        try await list(rows, in: rig)
        let refreshed = state.visibleEntries(sort: sort, showsSubtitles: false)
        #expect(refreshed.count == rows.count && refreshed.dropFirst(256).first == rows[256])
        #expect(!state.isArranging(sort: sort, showsSubtitles: false))
        await state.arrange(sort: sort, showsSubtitles: false)
        #expect(state.arrangedRevision == priorRevision)

        rows[0] = video("Clip0.mkv", modified: 10_000)
        try await list(rows, in: rig)
        let waiting = state.visibleEntries(sort: sort, showsSubtitles: false)
        #expect(waiting.count == rows.count && waiting.first == rows[0])
        #expect(state.isArranging(sort: sort, showsSubtitles: false))
        await state.arrange(sort: sort, showsSubtitles: false)
        #expect(state.visibleEntries(sort: sort, showsSubtitles: false).last == rows[0])
        #expect(state.order(of: rows[0]) == 511)
    }

    @Test(.timeLimit(.minutes(1))) func replacingOneFilePreservesSiblingReadsAndTheirFailureSummary() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("drive-same-url-retained-batch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let drive = GatedDrive(id: "quarkfs"), gate = PageReaderGate()
        let old = video(), changed = video(tag: "v2"), kept = video("Pending.mkv")
        let calls = DriveFakeLock(0)
        let service = LiveDrivePictureService(
            lookup: nil, frameCache: DriveFrameCache(directory: dir.appendingPathComponent("frames")),
            meteredMonitor: StaticDriveMeteredPathMonitor(isMetered: false),
            allowAutomaticQuarkFSRemoteSampling: true,
            remoteReader: { source, _, _ in
                calls.withLock { $0 += 1 }
                if source.url.lastPathComponent == kept.name { await gate.enter(kept.name) }
                return RemotePosterSampleResult(outcome: .none(reason: "fixture", candidates: []),
                                                failure: .noData, bytesRead: 12)
            }, cachedBytesReader: { _, _ in nil })
        service.apply(DrivePicturePolicy(persistHistory: false, onlineMatching: false))
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")),
            open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [drive] },
            sleep: { _ in })
        let state = NASBrowserState(environment: env, services: DriveBrowserServices(
            listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: service, lookup: NoDriveOnlineLookup()))
        let observer = Task { await state.followPictureStatus() }
        defer { gate.releaseAllAndAutoRelease(); observer.cancel(); service.endSession() }
        state.refreshDrives()
        drive.answerNext(.success([old, kept]))
        state.selectDrive(drive.id)
        try await yieldUntil { !state.loading && state.files == [old, kept] }
        let a = try #require(state.pictureModel(for: old, order: 0))
        let b = try #require(state.pictureModel(for: kept, order: 1))
        a.appear()
        try await yieldUntil { a.hasFailed && state.pictureStatus.readFailures.noData == 1 }
        b.appear()
        await gate.waitStarted(kept.name)
        #expect(service.status.driveReadsFinished == 1 && service.status.driveReadsTotal == 2)
        drive.answerNext(.success([changed, kept]))
        state.reload()
        try await yieldUntil { !state.loading && state.files == [changed, kept] }
        #expect(state.pictureModel(for: kept, order: 1) === b)
        #expect(service.status.driveReadsFinished == 0 && service.status.driveReadsTotal == 1)
        #expect(service.countedFailureCacheKeys.isEmpty && state.failedPictures == 0)
        gate.releaseAllAndAutoRelease()
        try await yieldUntil { b.hasFailed && state.pictureStatus.driveReadsFinished == 1 && state.showsReadingDone }
        #expect(state.pictureStatus.driveReadsTotal == 1 && state.pictureStatus.readFailures.noData == 1)
        #expect(service.countedFailureCacheKeys == [b.request.identity.cacheKey])
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func deferredDetailActionUsesTheCurrentVersionAndIgnoresRemovedRows() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        let original = video(), changed = video(tag: "v2")
        let neighbor = video("Separate.2021.mkv")
        try await list([original, neighbor], in: rig, first: true)
        let menuAction = { rig.state.showDetail(original) }
        try await list([changed, neighbor], in: rig)
        menuAction()
        #expect(rig.state.detail?.entry == changed)
        let binding = try #require(rig.state.detail?.binding)
        menuAction()
        #expect(rig.state.detail?.binding === binding)

        try await list([neighbor], in: rig)
        menuAction()
        #expect(rig.state.detail == nil)
        rig.state.showDetail(neighbor)
        menuAction()
        #expect(rig.state.detail?.entry == neighbor)
    }

    @Test func sameURLChangingToAFolderClosesDetailAndDropsTheMediaSelection() async throws {
        let rig = try Rig(drive: GatedDrive(id: "quarkfs"))
        let file = video()
        try await list([file], in: rig, first: true)
        _ = try #require(rig.state.pictureModel(for: file, order: 0))
        rig.state.showDetail(file)
        rig.state.selectAll(in: [file])
        let folder = entry(file.name, .folder)
        try await list([folder], in: rig)
        #expect(rig.state.detail == nil && rig.state.itemSelection.isEmpty)
        #expect(rig.state.pictureModel(for: file, order: 0) == nil)
    }
}
