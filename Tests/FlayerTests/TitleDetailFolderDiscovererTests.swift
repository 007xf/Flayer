import Foundation
import Testing
@testable import Flayer

private final class PassiveDriveFake: RemoteDriveProvider, @unchecked Sendable {
    let id: String
    let displayName: String
    let baseURL: URL
    private let lock = NSLock()
    private var entriesByPath: [String: [NetworkShareEntry]]
    private var ready: Bool
    private var listCount = 0
    private var passiveCount = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var holdNext = false
    private var arrived: CheckedContinuation<Void, Never>?

    private static func normalizePath(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    init(id: String = "fake-drive", displayName: String = "测试网盘", baseURL: URL, ready: Bool = true,
         entriesByPath: [String: [NetworkShareEntry]] = [:]) {
        self.id = id
        self.displayName = displayName
        self.baseURL = WebDAVClient.directoryURL(baseURL)
        self.ready = ready
        self.entriesByPath = Dictionary(uniqueKeysWithValues: entriesByPath.map { (Self.normalizePath($0.key), $0.value) })
    }

    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: baseURL) }
    var passiveCalls: Int { lock.withLock { passiveCount } }
    var activeListCalls: Int { lock.withLock { listCount } }

    func setHoldNext(_ hold: Bool) {
        lock.withLock { holdNext = hold }
    }

    func waitForPassiveCall() async {
        let alreadyHolding = lock.withLock { gate != nil }
        if alreadyHolding { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if gate != nil {
                    continuation.resume()
                } else {
                    arrived = continuation
                }
            }
        }
    }

    func releaseHold() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            let pending = gate
            gate = nil
            return pending
        }
        continuation?.resume()
    }

    func ownership(of url: URL) -> Int? {
        WebDAVClient.isInside(url, base: baseURL) ? WebDAVClient.pathComponents(baseURL).count : nil
    }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        lock.withLock { listCount += 1 }
        return entriesByPath[Self.normalizePath(WebDAVClient.directoryURL(folder.url).path)] ?? []
    }

    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        let shouldHold: Bool = lock.withLock {
            passiveCount += 1
            if !ready { return false }
            if holdNext { holdNext = false; return true }
            return false
        }
        let isReady = lock.withLock { ready }
        guard isReady else { return nil }
        if shouldHold {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                        gate = continuation
                        let w = arrived
                        arrived = nil
                        return w
                    }
                    waiter?.resume()
                }
            } onCancel: {
                self.releaseHold()
            }
        }
        guard !Task.isCancelled else { return nil }
        return lock.withLock { entriesByPath[Self.normalizePath(WebDAVClient.directoryURL(folder.url).path)] }
    }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        stableSource(for: entry)
    }

    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        throw URLError(.resourceUnavailable)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@MainActor
@Suite("Title detail folder discovery")
struct TitleDetailFolderDiscovererTests {
    @Test func localFolderDiscoveryAddsSiblingEpisodesAndExcludesUnrelatedFilmAudioAndPlaylists() async throws {
        let rig = try HomeLibraryRig(label: "discover-local")
        defer { rig.finish() }
        let seriesDir = rig.root.appendingPathComponent("动漫/（2007）晴空物语", isDirectory: true)
        try FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)

        let ep1Name = "【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv"
        let ep2Name = "【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】.mkv"
        let ep3Name = "【S01】【03】【晴朗的下午】【HEVC 3840×2160 FLAC】.mkv"
        let filmName = "Silent Harbor (2014).mkv"
        let audioName = "【S01】【01】【起跑的少女】.flac"
        let playlistName = "series.m3u8"
        for name in [ep1Name, ep2Name, ep3Name, filmName, audioName, playlistName] {
            try Data([0x00]).write(to: seriesDir.appendingPathComponent(name))
        }

        // Only episode 1 was played; episode 2 was marked watched without being in recent.
        let played = try rig.insert(ep1Name, daysAgo: 1, duration: 1_440, position: 300, folder: seriesDir.path)
        let ep2URL = seriesDir.appendingPathComponent(ep2Name)
        rig.library.setWatched([MediaSource(url: ep2URL)], watched: true, persistHistory: true)

        let wall = HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        #expect(title.items.count == 1)

        let discoverer = TitleDetailFolderDiscoverer(readWatchStates: { [library = rig.library] paths in
            await library.watchStates(for: paths)
        })
        let store = try #require(rig.library.artworkStore)
        let service = FlayerTitleDetailService(
            reader: TitleDetailLocalReader(databaseURL: rig.library.databaseURL),
            discoverer: discoverer,
            store: store,
            posters: FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: true),
            online: nil,
            allowsMatching: { false },
            recordsHistory: { true },
            isPassive: false
        )

        var results: [TitleDetailLocal] = []
        for await update in service.localDetailsUpdates(for: title) {
            results.append(update)
        }
        #expect(results.count == 2, "yields database result first, then merged folder result")
        #expect(results[0].files.count == 1 && results[0].files[0].id == played.id)

        let merged = results[1]
        #expect(merged.files.count == 3)
        #expect(merged.files.map(\.episode) == [1, 2, 3])
        #expect(merged.files.map(\.episodeTitle) == ["起跑的少女", "努力的结果", "晴朗的下午"])
        #expect(merged.files[0].id == played.id && merged.files[0].id > 0)
        #expect(merged.files[1].id < 0 && merged.files[2].id < 0, "discovered files use negative non-colliding ids")
        #expect(merged.files[1].id == TitleDetailFile.ephemeralID(for: ep2URL))
        #expect(merged.files[1].watched, "watch state filled via batch read")
        #expect(!merged.files[2].watched)
    }

    @Test(arguments: 2...6)
    func quotedOrdinalSubfolderIsEpisodeLike(fileCount: Int) async throws {
        let series = URL(fileURLWithPath: "/Downloads/星环战记 (2012)", isDirectory: true)
        let unitFolder = series.appendingPathComponent("晴空物语", isDirectory: true)
        let played = TitleDetailFile(id: 1, url: series.appendingPathComponent("星环战记 S01E01.mkv"),
                                     title: "星环战记", season: 1, episode: 1, duration: 1440)
        let names = [
            "01 ｜“归航”.mkv",
            "０２ |\"雾港的回声\".mkv",
            "3｜「灯塔的约定」.mkv",
            "04|‘时轨之门’.mkv",
            "05｜『晴空物语』.mkv",
            "006 |《星环战记》.mkv",
        ]
        let episodeTitles = ["归航", "雾港的回声", "灯塔的约定", "时轨之门", "晴空物语", "星环战记"]
        let entries = names.prefix(fileCount).map { name in
            TitleDetailFolderDiscoverer.DiscoveredEntry(
                url: unitFolder.appendingPathComponent(name), isDirectory: false, name: name
            )
        }
        let discoverer = TitleDetailFolderDiscoverer(
            listLocalFolder: { folder in
                if folder.path == series.path {
                    return [TitleDetailFolderDiscoverer.DiscoveredEntry(
                        url: unitFolder, isDirectory: true, name: unitFolder.lastPathComponent
                    )]
                }
                if folder.path == unitFolder.path { return Array(entries.reversed()) }
                return nil
            },
            readWatchStates: { _ in
                switch fileCount {
                case 2:
                    return Dictionary(uniqueKeysWithValues: entries.map { ($0.url.path, DriveWatchState(duration: 1440)) })
                case 6:
                    return Dictionary(uniqueKeysWithValues: entries.map { ($0.url.path, DriveWatchState(duration: 1440)) })
                default:
                    return [:]
                }
            }
        )

        let discovered = await discoverer.discoverAll(
            existingFiles: [played], keys: ["星环战记|2012"], isSeries: true
        )
        let unit = try #require(discovered.units.first)
        #expect(unit.classification == .episodeLike)
        #expect(unit.files.map(\.episode) == Array(1...fileCount).map(Optional.some))
        #expect(unit.files.map(\.episodeTitle) == episodeTitles.prefix(fileCount).map(Optional.some))
        #expect(discovered.filmFiles.isEmpty)
    }

    @Test func quotedOrdinalClassifyUnitHandlesMixedFoldersAndPreservesD22DurationRules() {
        let unitDir = URL(fileURLWithPath: "/Downloads/星环战记 (2012)/晴空物语", isDirectory: true)
        func file(_ id: Int64, _ name: String, episode: Int? = nil, duration: Double = 0) -> TitleDetailFile {
            TitleDetailFile(id: id, url: unitDir.appendingPathComponent(name), title: name, episode: episode, duration: duration)
        }

        // Mixed 2–6 folder with >= 2 quoted-ordinal files is episode-like (even when one file has a different name).
        let mixed = [
            file(1, "01 ｜“归航”.mkv", episode: 1),
            file(2, "02 |\"雾港的回声\".mkv", episode: 2),
            file(3, "幕后访谈.mkv"),
        ]
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: mixed, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .episodeLike)

        // Direct classifyUnit call with episode == nil on 2 quoted-ordinal files still classifies as episode-like.
        let twoUnparsed = [
            file(1, "01 ｜“归航”.mkv"),
            file(2, "02 ｜“雾港的回声”.mkv"),
        ]
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: twoUnparsed, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .episodeLike)

        // Only 1 quoted-ordinal file plus an unnumbered file stays film-like.
        let singleQuoted = [
            file(1, "01 ｜“归航”.mkv", episode: 1),
            file(2, "雾港的回声.mkv"),
        ]
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: singleQuoted, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike)

        // D2.2 duration rules are preserved: 1 main video + tiny extra stays film-like even with quoted-ordinal names.
        let mainAndTinyExtra = [
            file(1, "01 ｜“雾港的回声”.mkv", episode: 1, duration: 1440),
            file(2, "02 ｜“归航”.mkv", episode: 2, duration: 240),
        ]
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: mainAndTinyExtra, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike)

        // D2.2 duration rules are preserved: 2–6 non-weak short clips (< 60% of series median) stay film-like.
        let shortClips = (1...4).map { idx in
            file(Int64(idx), "0\(idx) ｜“晴空物语”.mkv", episode: idx, duration: 600)
        }
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: shortClips, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike)

        // Non-quoted bare counters in a non-weak unit stay film-like.
        let bareCounters = [file(1, "01.mkv"), file(2, "02.mkv")]
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: bareCounters, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike)
    }

    @Test func quotedOrdinalClassifyUnitCameraGuardAndPreservationCases() {
        let unitDir = URL(fileURLWithPath: "/Downloads/星环战记 (2012)/晴空物语", isDirectory: true)
        func file(_ id: Int64, _ name: String, episode: Int? = nil, duration: Double = 0) -> TitleDetailFile {
            TitleDetailFile(id: id, url: unitDir.appendingPathComponent(name), title: name, episode: episode, duration: duration)
        }

        // 1.9(a): Quoted-ordinal wrappers around camera/device stems do not trigger episode-like classification.
        let cameraNames = ["01 ｜“IMG_20240101”.mkv", "02 ｜“IMG_20240102”.mkv"]
        for name in cameraNames {
            #expect(!MediaTitleParser.hasQuotedListOrdinal(name))
            let parsed = MediaTitleParser.parse(url: unitDir.appendingPathComponent(name), maxYear: 2027)
            #expect(parsed.kind == .homeVideo && parsed.episode == nil && parsed.listOrdinal == nil)
        }
        let cameraFiles = cameraNames.enumerated().map { idx, name in
            file(Int64(idx + 1), name)
        }
        #expect(TitleDetailFolderDiscoverer.classifyUnit(files: cameraFiles, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike)

        // 4.1: Non-weak preservation for 3–6 bare counters (`01.mkv`..`06.mkv`).
        let bareNames = ["01.mkv", "02.mkv", "03.mkv", "04.mkv", "05.mkv", "06.mkv"]
        for count in 3...6 {
            let subset = bareNames.prefix(count).enumerated().map { idx, name in file(Int64(idx + 1), name) }
            #expect(TitleDetailFolderDiscoverer.classifyUnit(files: subset, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike,
                    "bare counters count=\(count) must stay film-like")
        }

        // 4.1: Non-weak preservation for 2–6 plain ordinal files (`01 Title.mkv`..`06 Title.mkv`).
        let plainOrdinalNames = [
            "01 晴空物语.mkv",
            "02 雾港的回声.mkv",
            "03 灯塔的约定.mkv",
            "04 时轨之门.mkv",
            "05 星环战记.mkv",
            "06 归航.mkv",
        ]
        for count in 2...6 {
            let subset = plainOrdinalNames.prefix(count).enumerated().map { idx, name in file(Int64(idx + 1), name) }
            #expect(TitleDetailFolderDiscoverer.classifyUnit(files: subset, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike,
                    "plain ordinal files count=\(count) must stay film-like")
        }

        // 4.1: Non-weak preservation for 2–6 unquoted bar-ordinal files (`01 | Intro.mp4`..`06 | End.mp4`).
        let unquotedBarNames = [
            "01 | Intro.mp4",
            "02 | Harbor.mp4",
            "03 | Lantern.mp4",
            "04 | Voyage.mp4",
            "05 | Return.mp4",
            "06 | End.mp4",
        ]
        for count in 2...6 {
            let subset = unquotedBarNames.prefix(count).enumerated().map { idx, name in file(Int64(idx + 1), name) }
            #expect(TitleDetailFolderDiscoverer.classifyUnit(files: subset, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike,
                    "unquoted bar-ordinal files count=\(count) must stay film-like")
        }

        // 4.1: Non-weak preservation for 2–6 CD / Part files.
        let cdNames = (1...6).map { "雾港的回声 CD\($0).mkv" }
        let partNames = (1...6).map { "雾港的回声 Part \($0).mkv" }
        for count in 2...6 {
            let cdSubset = cdNames.prefix(count).enumerated().map { idx, name in file(Int64(idx + 1), name) }
            #expect(TitleDetailFolderDiscoverer.classifyUnit(files: cdSubset, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike,
                    "CD files count=\(count) must stay film-like")

            let partSubset = partNames.prefix(count).enumerated().map { idx, name in file(Int64(idx + 1), name) }
            #expect(TitleDetailFolderDiscoverer.classifyUnit(files: partSubset, isWeakUnit: false, seriesMedianEpisodeSeconds: 1440) == .filmLike,
                    "Part files count=\(count) must stay film-like")
        }

        // 4.1: Weak unit (`isWeakUnit: true`) with 2–6 quoted-ordinal files classifies as episode-like.
        let quotedNames = [
            "01 ｜“归航”.mkv",
            "０２ |\"雾港的回声\".mkv",
            "3｜「灯塔的约定」.mkv",
            "04|‘时轨之门’.mkv",
            "05｜『晴空物语』.mkv",
            "006 |《星环战记》.mkv",
        ]
        for count in 2...6 {
            let subset = quotedNames.prefix(count).enumerated().map { idx, name in file(Int64(idx + 1), name) }
            #expect(TitleDetailFolderDiscoverer.classifyUnit(files: subset, isWeakUnit: true, seriesMedianEpisodeSeconds: 1440) == .episodeLike,
                    "weak unit quoted-ordinal files count=\(count) must classify as episode-like")
        }
    }

    @Test func siblingSeasonFoldersAreListedOneLevelOnlyWithinTheCap() async throws {
        let rig = try HomeLibraryRig(label: "discover-seasons")
        defer { rig.finish() }
        let root = rig.root.appendingPathComponent("动漫/（2006）远山纪行", isDirectory: true)
        let s1 = root.appendingPathComponent("S01", isDirectory: true)
        let s2 = root.appendingPathComponent("S02", isDirectory: true)
        let s3 = root.appendingPathComponent("S03", isDirectory: true)
        let s4 = root.appendingPathComponent("S04", isDirectory: true)
        let s5 = root.appendingPathComponent("S05", isDirectory: true)
        let nested = s1.appendingPathComponent("Season 9", isDirectory: true)
        for dir in [s1, s2, s3, s4, s5, nested] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let ep1 = "【S01】【01】【启程之日】【HEVC 3840×2160P FLAC】.mkv"
        let ep2 = "【S02】【01】【重逢之日】【HEVC 3840×2160P FLAC】.mkv"
        let ep3 = "【S03】【01】【远方】【HEVC 3840×2160P FLAC】.mkv"
        let ep4 = "【S04】【01】【归途】【HEVC 3840×2160P FLAC】.mkv"
        let ep5 = "【S05】【01】【终章】【HEVC 3840×2160P FLAC】.mkv"
        let deep = "【S09】【01】【深层】【HEVC 3840×2160P FLAC】.mkv"
        try Data([0]).write(to: s1.appendingPathComponent(ep1))
        try Data([0]).write(to: s2.appendingPathComponent(ep2))
        try Data([0]).write(to: s3.appendingPathComponent(ep3))
        try Data([0]).write(to: s4.appendingPathComponent(ep4))
        try Data([0]).write(to: s5.appendingPathComponent(ep5))
        try Data([0]).write(to: nested.appendingPathComponent(deep))

        let played = try rig.insert(ep1, daysAgo: 1, duration: 1_440, watched: true, folder: s1.path)
        let file = TitleDetailFile(id: played.id, url: played.url, title: ep1, season: 1, episode: 1, watched: true)
        let discoverer = TitleDetailFolderDiscoverer()
        let discovered = await discoverer.discover(existingFiles: [file], keys: ["远山纪行|2006"], isSeries: true)
        let seasons = Set(discovered.compactMap(\.season))
        // S01 (initial) + S02, S03, S04 = 4 folders max; S05 is beyond the 4-folder cap and nested Season 9 is never recursed into.
        #expect(seasons == [2, 3, 4])
        #expect(!seasons.contains(5))
        #expect(!seasons.contains(9))
    }

    @Test func driveDiscoveryListsReadyProviderAndNeverLaunchesUnreadyBridge() async throws {
        let base = try #require(URL(string: "http://127.0.0.1:18686/"))
        func remoteURL(_ rel: String) throws -> URL {
            var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            c.path = "/" + rel
            return try #require(c.url)
        }
        let dirPath = "/动漫/（2007）晴空物语/"
        let ep1URL = try remoteURL("动漫/（2007）晴空物语/【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv")
        let ep2URL = try remoteURL("动漫/（2007）晴空物语/【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】.mkv")
        let ep3URL = try remoteURL("动漫/（2007）晴空物语/【S01】【03】【晴朗的下午】【HEVC 3840×2160 FLAC】.mkv")
        let otherURL = try remoteURL("动漫/（2007）晴空物语/Silent Harbor (2014).mkv")

        let readyDrive = PassiveDriveFake(baseURL: base, ready: true, entriesByPath: [
            dirPath: [
                NetworkShareEntry(url: ep1URL, name: ep1URL.lastPathComponent, kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: ep2URL.lastPathComponent, kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep3URL, name: ep3URL.lastPathComponent, kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: otherURL, name: otherURL.lastPathComponent, kind: .media, size: nil, modified: nil),
            ]
        ])
        let registry = RemoteDriveRegistry()
        registry.setProviders([readyDrive], for: RemoteDriveGroup("test-drive"))

        let existing = [TitleDetailFile(id: 7, url: ep1URL, title: "ep1", season: 1, episode: 1, watched: true)]
        let discoverer = TitleDetailFolderDiscoverer(drives: registry, acceptsRemote: { registry.owns($0) })
        let discovered = await discoverer.discover(existingFiles: existing, keys: ["晴空物语|2007"], isSeries: true)
        #expect(discovered.count == 2)
        #expect(discovered.compactMap(\.episode).sorted() == [2, 3])
        #expect(discovered.allSatisfy { $0.id < 0 })
        #expect(readyDrive.passiveCalls == 1 && readyDrive.activeListCalls == 0)

        // Unready generic provider returns nil without calling list(_:).
        let unreadyFake = PassiveDriveFake(id: "unready", displayName: "离线网盘", baseURL: base, ready: false, entriesByPath: [
            dirPath: [
                NetworkShareEntry(url: ep1URL, name: ep1URL.lastPathComponent, kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: ep2URL.lastPathComponent, kind: .media, size: nil, modified: nil),
            ]
        ])
        let unreadyFakeRegistry = RemoteDriveRegistry()
        unreadyFakeRegistry.setProviders([unreadyFake], for: RemoteDriveGroup("unready-test"))
        let unreadyFakeDiscoverer = TitleDetailFolderDiscoverer(drives: unreadyFakeRegistry, acceptsRemote: { unreadyFakeRegistry.owns($0) })
        let unreadyFakeResult = await unreadyFakeDiscoverer.discover(existingFiles: existing, keys: ["晴空物语|2007"], isSeries: true)
        #expect(unreadyFakeResult.isEmpty)
        #expect(unreadyFake.activeListCalls == 0)

        // Unready QuarkFS bridge: listIfReady returns nil without launching QuarkFSStarter or listing.
        let launches = LockedCounter()
        let fakeApp = FileManager.default.temporaryDirectory.appendingPathComponent("FakeQuark-\(UUID().uuidString).app")
        let bridge = QuarkFSBridge(
            credentialsURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing-creds-\(UUID().uuidString).json"),
            installedApplication: { fakeApp },
            installedVersion: { "1.1.2" },
            applicationRunning: { false },
            loopbackListeners: { _ in [] }
        )
        let starter = QuarkFSStarter(bridge: bridge, launch: { launches.increment() }, timeout: 1, interval: 0.1)
        let quarkProvider = bridge.provider(starter: starter)
        let unreadyRegistry = RemoteDriveRegistry()
        unreadyRegistry.setProviders([quarkProvider], for: .quarkFS)
        let quarkURL = try #require(URL(string: "http://127.0.0.1:8686/Show/Show%20S01E01.mkv"))
        let unreadyDiscoverer = TitleDetailFolderDiscoverer(drives: unreadyRegistry, acceptsRemote: { unreadyRegistry.owns($0) })
        let unreadyResult = await unreadyDiscoverer.discover(
            existingFiles: [TitleDetailFile(id: 9, url: quarkURL, title: "Show S01E01", season: 1, episode: 1)],
            keys: ["show"], isSeries: true
        )
        #expect(unreadyResult.isEmpty)
        #expect(launches.value == 0, "passive discovery must never launch QuarkFS")
    }

    @Test func historyOffAndPassiveModeSkipDiscoveryCompletely() async throws {
        let rig = try HomeLibraryRig(label: "discover-history-off")
        defer { rig.finish() }
        let dir = rig.root.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([0]).write(to: dir.appendingPathComponent("Night Shift S01E01.mkv"))
        try Data([0]).write(to: dir.appendingPathComponent("Night Shift S01E02.mkv"))
        _ = try rig.insert("Night Shift S01E01.mkv", daysAgo: 1, duration: 1_440, folder: dir.path)
        let wall = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)

        let listCalls = LockedCounter()
        let discoverer = TitleDetailFolderDiscoverer(listLocalFolder: { folder in
            listCalls.increment()
            return TitleDetailFolderDiscoverer.defaultListLocalFolder(folder)
        })
        let store = try #require(rig.library.artworkStore)

        let historyOff = FlayerTitleDetailService(
            reader: TitleDetailLocalReader(databaseURL: rig.library.databaseURL, fileExists: { _ in true }),
            discoverer: discoverer, store: store,
            posters: FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: true),
            online: nil, allowsMatching: { false }, recordsHistory: { false }, isPassive: false
        )
        var offUpdates: [TitleDetailLocal] = []
        for await item in historyOff.localDetailsUpdates(for: title) { offUpdates.append(item) }
        #expect(offUpdates.count == 1 && offUpdates[0].files.count == 1)
        #expect(listCalls.value == 0)

        let passive = FlayerTitleDetailService(
            reader: TitleDetailLocalReader(databaseURL: rig.library.databaseURL, fileExists: { _ in true }),
            discoverer: discoverer, store: store,
            posters: FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: true),
            online: nil, allowsMatching: { false }, recordsHistory: { true }, isPassive: true
        )
        var passiveUpdates: [TitleDetailLocal] = []
        for await item in passive.localDetailsUpdates(for: title) { passiveUpdates.append(item) }
        #expect(passiveUpdates.count == 1 && listCalls.value == 0)
    }

    @Test func cancellationDropsLateDiscoveryResultAndSelectedSeasonSurvivesMerge() async throws {
        let rig = try HomeLibraryRig(label: "discover-cancel")
        defer { rig.finish() }
        let base = try #require(URL(string: "http://127.0.0.1:18687/"))
        let ep1URL = try #require(URL(string: "http://127.0.0.1:18687/Show/Night%20Shift%20S01E01.mkv"))
        let ep2URL = try #require(URL(string: "http://127.0.0.1:18687/Show/Night%20Shift%20S01E02.mkv"))
        let epS2URL = try #require(URL(string: "http://127.0.0.1:18687/Show/Night%20Shift%20S02E01.mkv"))
        let db = try #require(rig.library.database)
        let played = HomeFixtures.epoch.addingTimeInterval(-86_400).timeIntervalSince1970
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, duration, resume_position)
            VALUES (?, 'Night Shift S01E01', 'url', 'mkv', 1, ?, ?, 1440, 300)
            """, [.text(ep1URL.absoluteString), .real(played), .real(played)])

        let fakeDrive = PassiveDriveFake(baseURL: base, ready: true, entriesByPath: [
            "/Show/": [
                NetworkShareEntry(url: ep1URL, name: "Night Shift S01E01.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: "Night Shift S01E02.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: epS2URL, name: "Night Shift S02E01.mkv", kind: .media, size: nil, modified: nil),
            ]
        ])
        let registry = RemoteDriveRegistry()
        registry.setProviders([fakeDrive], for: RemoteDriveGroup("cancel-test"))
        let discoverer = TitleDetailFolderDiscoverer(drives: registry, acceptsRemote: { registry.owns($0) }, cacheLifetime: 0)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: nil,
            builder: HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { registry.owns($0) }),
            discoverer: discoverer, isPassive: false
        )
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)

        // 1. Stop / cancel drops a late discovery result.
        fakeDrive.setHoldNext(true)
        let cancelledModel = TitleDetailModel(title: title, home: home)
        let runTask = Task { await cancelledModel.run() }
        await fakeDrive.waitForPassiveCall()
        #expect(cancelledModel.local.files.count == 1)
        cancelledModel.stop()
        runTask.cancel()
        fakeDrive.releaseHold()
        await runTask.value
        #expect(cancelledModel.local.files.count == 1, "late discovery result dropped after stop/cancel")

        // 2. When not cancelled, second result merges cleanly and preserves selectedSeason.
        let liveModel = TitleDetailModel(title: title, home: home)
        liveModel.selectedSeason = .numbered(1)
        await liveModel.run()
        #expect(liveModel.local.files.count == 3)
        #expect(liveModel.selectedSeason == .numbered(1))
    }

    @Test func rowActionsApplyDatabaseUpdateImmediatelyWhileDiscoveryIsHeldAndDropStaleReload() async throws {
        let rig = try HomeLibraryRig(label: "reload-immediate")
        defer { rig.finish() }
        let base = try #require(URL(string: "http://127.0.0.1:18695/"))
        let ep1URL = try #require(URL(string: "http://127.0.0.1:18695/Show/Beacon%20S01E01.mkv"))
        let ep2URL = try #require(URL(string: "http://127.0.0.1:18695/Show/Beacon%20S01E02.mkv"))
        let ep3URL = try #require(URL(string: "http://127.0.0.1:18695/Show/Beacon%20S01E03.mkv"))
        let db = try #require(rig.library.database)
        let played = HomeFixtures.epoch.addingTimeInterval(-3_600).timeIntervalSince1970
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
            VALUES (?, 'Beacon S01E01', 'url', 'mkv', 1, ?, ?, 1, 1440, 300, 0)
            """, [.text(ep1URL.absoluteString), .real(played), .real(played)])
        let ep1ID = try #require(rig.library.item(for: ep1URL)?.id)

        let fakeDrive = PassiveDriveFake(baseURL: base, ready: true, entriesByPath: [
            "/Show": [
                NetworkShareEntry(url: ep1URL, name: "Beacon S01E01.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: "Beacon S01E02.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep3URL, name: "Beacon S01E03.mkv", kind: .media, size: nil, modified: nil),
            ]
        ])
        let registry = RemoteDriveRegistry()
        registry.setProviders([fakeDrive], for: RemoteDriveGroup("reload-test"))
        let discoverer = TitleDetailFolderDiscoverer(
            drives: registry, acceptsRemote: { registry.owns($0) },
            readWatchStates: { [library = rig.library] paths in await library.watchStates(for: paths) },
            cacheLifetime: 0
        )
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: nil,
            builder: HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { registry.owns($0) }),
            discoverer: discoverer, drives: registry, isPassive: false
        )
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        let model = TitleDetailModel(title: title, home: home)
        await model.run()
        #expect(model.local.files.count == 3)
        #expect(model.local.files.first { $0.id == ep1ID }?.watched == false)

        // Hold discovery back: marking watched must apply the DB-only update immediately without waiting for the drive.
        fakeDrive.setHoldNext(true)
        _ = await model.markWatchedAndReload(fileID: ep1ID, watched: true, drives: registry)
        await fakeDrive.waitForPassiveCall()
        #expect(model.local.files.first { $0.id == ep1ID }?.watched == true,
                "DB-only update applies immediately while slow drive discovery is still held")

        // Issue a newer action (mark unwatched) while the earlier reload's discovery is still held.
        let olderReloadTask = model.localReloadTask
        _ = await model.markWatchedAndReload(fileID: ep1ID, watched: false, drives: registry)
        fakeDrive.releaseHold()
        await olderReloadTask?.value
        await model.localReloadTask?.value

        #expect(model.local.files.count == 3, "merged discovery result arrives for the newer reload")
        #expect(model.local.files.first { $0.id == ep1ID }?.watched == false,
                "stale earlier reload cannot overwrite newer unwatched state")
    }

    @Test func discoveryCacheInvalidatesWhenDriveRevisionChangesAndLocalListingEnforcesEntryCap() async throws {
        // 1. Remote cache key includes resolutionCacheRevision.
        let base = try #require(URL(string: "http://127.0.0.1:18698/"))
        let ep1URL = try #require(URL(string: "http://127.0.0.1:18698/Show/Harbor%20S01E01.mkv"))
        let ep2URL = try #require(URL(string: "http://127.0.0.1:18698/Show/Harbor%20S01E02.mkv"))
        let ep3URL = try #require(URL(string: "http://127.0.0.1:18698/Show/Harbor%20S01E03.mkv"))

        let providerA = PassiveDriveFake(id: "rev-a", displayName: "A", baseURL: base, ready: true, entriesByPath: [
            "/Show": [
                NetworkShareEntry(url: ep1URL, name: "Harbor S01E01.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: "Harbor S01E02.mkv", kind: .media, size: nil, modified: nil),
            ]
        ])
        let providerB = PassiveDriveFake(id: "rev-b", displayName: "B", baseURL: base, ready: true, entriesByPath: [
            "/Show": [
                NetworkShareEntry(url: ep1URL, name: "Harbor S01E01.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep2URL, name: "Harbor S01E02.mkv", kind: .media, size: nil, modified: nil),
                NetworkShareEntry(url: ep3URL, name: "Harbor S01E03.mkv", kind: .media, size: nil, modified: nil),
            ]
        ])
        let registry = RemoteDriveRegistry()
        let group = RemoteDriveGroup("rev-test")
        registry.setProviders([providerA], for: group)

        let existing = [TitleDetailFile(id: 1, url: ep1URL, title: "Harbor S01E01", season: 1, episode: 1)]
        let discoverer = TitleDetailFolderDiscoverer(drives: registry, acceptsRemote: { registry.owns($0) }, cacheLifetime: 60)

        let first = await discoverer.discover(existingFiles: existing, keys: ["harbor"], isSeries: true)
        #expect(first.compactMap(\.episode) == [2])
        #expect(providerA.passiveCalls == 1)

        // Second call within 60s hits cache when revision is unchanged.
        let cached = await discoverer.discover(existingFiles: existing, keys: ["harbor"], isSeries: true)
        #expect(cached.compactMap(\.episode) == [2])
        #expect(providerA.passiveCalls == 1)

        // Changing registered providers bumps resolutionCacheRevision and bypasses the old cache entry.
        registry.setProviders([providerB], for: group)
        let afterChange = await discoverer.discover(existingFiles: existing, keys: ["harbor"], isSeries: true)
        #expect(afterChange.compactMap(\.episode).sorted() == [2, 3])
        #expect(providerB.passiveCalls == 1)

        // 2. Local folder listing enforces the entry cap like WebDAVClient.entryLimit.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try Data([0x00]).write(to: tempDir.appendingPathComponent("a.mkv"))
        try Data([0x00]).write(to: tempDir.appendingPathComponent("b.mkv"))
        #expect(TitleDetailFolderDiscoverer.defaultListLocalFolder(tempDir, limit: 2)?.count == 2)
        try Data([0x00]).write(to: tempDir.appendingPathComponent("c.mkv"))
        #expect(TitleDetailFolderDiscoverer.defaultListLocalFolder(tempDir, limit: 2) == nil,
                "folder exceeding entry limit is refused like WebDAVClient.entryLimit")
    }

    @Test func discoveryPopulatesFractionalEpisodeSpecialTagAndIsSpecialAcrossLayouts() async throws {
        let rig = try HomeLibraryRig(label: "discover-specials")
        defer { rig.finish() }

        // Layout 1: 星环战记 with S01/ (episodes + 08.5 + 17.5 + 2 OVAs) and S02/.
        let xRoot = rig.root.appendingPathComponent("动漫/（2006）星环战记", isDirectory: true)
        let xS01 = xRoot.appendingPathComponent("S01", isDirectory: true)
        let xS02 = xRoot.appendingPathComponent("S02", isDirectory: true)
        try FileManager.default.createDirectory(at: xS01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: xS02, withIntermediateDirectories: true)

        let ep1Name = "【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv"
        let ep2Name = "【S01】【02】【转折】【HEVC 3840×2160P FLAC】.mkv"
        let r85Name = "【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv"
        let r175Name = "【S01】【17.5】【面具 の 真相】【HEVC 3840×2160P FLAC】.mkv"
        let ovaEmptyName = "【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv"
        let ovaTitledName = "【S01】【OVA】【星之梦境】【HEVC 3840×2160P FLAC】星之梦境.mkv"
        let s02Ep1Name = "【S02】【01】【新篇】【HEVC 3840×2160P FLAC】.mkv"
        for name in [ep1Name, ep2Name, r85Name, r175Name, ovaEmptyName, ovaTitledName] {
            try Data([0x00]).write(to: xS01.appendingPathComponent(name))
        }
        try Data([0x00]).write(to: xS02.appendingPathComponent(s02Ep1Name))

        let playedX = try rig.insert(ep1Name, daysAgo: 1, duration: 1_440, watched: true, folder: xS01.path)
        let discoverer = TitleDetailFolderDiscoverer()
        let discoveredX = await discoverer.discover(
            existingFiles: [TitleDetailFile(id: playedX.id, url: playedX.url, title: ep1Name, season: 1, episode: 1)],
            keys: ["星环战记|2006"],
            isSeries: true
        )
        #expect(discoveredX.count == 6)
        let d85 = try #require(discoveredX.first { $0.fractionalEpisode == "8.5" })
        #expect(d85.isSpecial && d85.season == 0 && d85.episode == nil && d85.episodeTitle == "面具 の 轨迹")
        let d175 = try #require(discoveredX.first { $0.fractionalEpisode == "17.5" })
        #expect(d175.isSpecial && d175.season == 0 && d175.episode == nil && d175.episodeTitle == "面具 の 真相")
        let dOVAs = discoveredX.filter { $0.specialTag == "OVA" }
        #expect(dOVAs.count == 2 && dOVAs.allSatisfy { $0.isSpecial && $0.season == 0 && $0.episode == nil })
        #expect(dOVAs.contains { $0.episodeTitle == "星之梦境" } && dOVAs.contains { $0.episodeTitle == nil })

        // Layout 2: 晴空物语 directly under series folder.
        let yDir = rig.root.appendingPathComponent("动漫/（2007）晴空物语", isDirectory: true)
        try FileManager.default.createDirectory(at: yDir, withIntermediateDirectories: true)
        let yEp1Name = "【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv"
        let yOVAName = "【S01】【OVA】【】【HEVC 3840×2160 FLAC】.mkv"
        try Data([0x00]).write(to: yDir.appendingPathComponent(yEp1Name))
        try Data([0x00]).write(to: yDir.appendingPathComponent(yOVAName))

        let playedY = try rig.insert(yEp1Name, daysAgo: 1, duration: 1_440, watched: true, folder: yDir.path)
        let discoveredY = await discoverer.discover(
            existingFiles: [TitleDetailFile(id: playedY.id, url: playedY.url, title: yEp1Name, season: 1, episode: 1)],
            keys: ["晴空物语|2007"],
            isSeries: true
        )
        #expect(discoveredY.count == 1)
        let yOVA = try #require(discoveredY.first)
        #expect(yOVA.isSpecial && yOVA.season == 0 && yOVA.episode == nil && yOVA.specialTag == "OVA" && yOVA.episodeTitle == nil)
    }
}
