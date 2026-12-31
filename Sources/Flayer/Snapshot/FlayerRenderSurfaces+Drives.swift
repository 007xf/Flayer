import AppKit
import SwiftUI

private typealias SampleText = FlayerRenderSampleText

// The drive browser's render surfaces (group `drives`, drive-browser spec 9). Fixtures use the seam's fakes and generated pictures only:
// no network, no drive, no mounted volume, no real home folder. The page host is photographed on the home stage (nothing plays); the
// panel host over the playing video.

extension FlayerRenderSurfaces {
    // MARK: Fixture data

    static func driveFixtureAccounts(pikPak: Bool = true, smb: Bool = true, servers: Bool = true, webdav: Bool = true) {
        var prefs = FlayerPreferences()
        prefs.onlinePosterNoticeDismissed = true
        prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        if smb { prefs.smbShares = [FlayerSMBShare(name: "Media (NAS)", url: URL(string: "smb://nas.local/media")!)] }
        if webdav { prefs.webDAVServers = [FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/")!, userName: "fixture")] }
        if pikPak { prefs.webDAVServers.append(FlayerWebDAVServer(name: "PikPak", baseURL: URL(string: FlayerWebDAVServer.pikPakAddress)!, userName: "fixture")) }
        if servers { prefs.mediaServers = [MediaServerAccount(kind: .jellyfin, name: "Living room", baseURL: URL(string: "http://jelly.local:8096")!, userName: "fixture")] }
        FlayerPreferencesStore.shared.value = prefs
    }

    static func driveEntries(_ items: [(String, NetworkShareEntry.Kind, Int64?)], base: String = "https://dav.example.com/Movies/") -> [NetworkShareEntry] {
        items.map { NetworkShareEntry(url: URL(string: base + $0.0.replacingOccurrences(of: " ", with: "%20"))!, name: $0.0, kind: $0.1, size: $0.2, modified: nil) }
    }

    static func driveFileEntries(under folder: URL, _ items: [(String, NetworkShareEntry.Kind, Int64?)]) -> [NetworkShareEntry] {
        items.map { NetworkShareEntry(url: folder.appendingPathComponent($0.0, isDirectory: $0.1 == .folder), name: $0.0, kind: $0.1, size: $0.2, modified: nil) }
    }

    static func quarkEntries(_ items: [(String, NetworkShareEntry.Kind, Int64?)]) -> [NetworkShareEntry] {
        driveEntries(items, base: "http://127.0.0.1:8686/")
    }

    static func driveRows(quark: RemoteDriveAvailability = .ready, webdav: Bool = true, pikPak: Bool = true) -> [NASBrowserState.DriveRow] {
        var rows: [NASBrowserState.DriveRow] = [.init(id: "quarkfs", title: FL("夸克网盘（QuarkFS）"), availability: quark)]
        for server in FlayerPreferencesStore.shared.value.webDAVServers {
            if server.isPikPak { if pikPak { rows.append(.init(id: server.driveID, title: server.name, availability: .ready)) } }
            else if webdav { rows.append(.init(id: server.driveID, title: server.name, availability: .ready)) }
        }
        return rows
    }

    static func serverItems(_ names: [(String, Int?, Double?)]) -> [MediaServerItem] {
        names.enumerated().compactMap { index, entry in
            var json: [String: Any] = ["Id": "item\(index)", "Name": entry.0, "Type": "Movie", "IsFolder": false, "RunTimeTicks": Int64(7_200 * 10_000_000)]
            if let year = entry.1 { json["ProductionYear"] = year }
            if let resume = entry.2 { json["UserData"] = ["PlaybackPositionTicks": Int64(resume * 10_000_000), "Played": false] }
            guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
            return try? JSONDecoder().decode(MediaServerItem.self, from: data)
        }
    }

    /// A browser state that touches nothing: fake services, no mounted volumes, no providers.
    static func driveState(_ session: FlayerSession) -> NASBrowserState {
        let nas = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: session.controller.playlist, open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, deviceID: "fixture") }, probe: { _ in throw CancellationError() }, dismiss: {},
            mountedVolumes: { [] }, drives: { [] })
        return NASBrowserState(environment: nas, services: .fakes())
    }

    // MARK: A season folder (grid and list)

    /// What a season folder fixture shows: the pictures of the 12 episodes and the state of the page around them.
    enum DriveSeasonScenario {
        /// Stills, frames, one in progress, watched, unwatched dots, a loading pair, a no-data file, a generated tile.
        case mixed
        /// Listing done, six tiles still loading.
        case picturesLoading
        /// Two files for which the drive sent no data.
        case noData
        /// Frame reading switched off: every picture is generated.
        case generated
        /// Frame reading finished with most tiles ending without a frame; footnote explains why.
        case readFailures
    }

    private static let seasonBase = "https://dav.example.com/Shows/Deep%20Sea/S01/"
    private static let seasonTitles = ["Arrival", "The Long Dive", "A Light Below", "Pressure", "The Quiet Trench", "Salt and Static", "Drift", "Return Trip",
                                       "Low Tide", "Instruments Down", "Open Water", "Surface"]

    static func seasonEpisodeURL(_ number: Int, name: String? = nil) -> URL {
        let file = name ?? String(format: "Deep Sea S01E%02d.mp4", number)
        return URL(string: seasonBase + file.replacingOccurrences(of: " ", with: "%20"))!
    }

    static func seasonEntries(longNames: Bool = false) -> [NetworkShareEntry] {
        var entries = [NetworkShareEntry(url: URL(string: seasonBase + "Extras/")!, name: "Extras", kind: .folder, size: nil, modified: nil)]
        for number in 1...12 {
            let name = longNames && number % 3 == 0
                ? String(format: "Abyssal Descent Below The Last Charted Light Extended Cut With Commentary Reel %02d.2160p.WEB-DL.DDP5.1.HEVC-GROUP.mkv", number)
                : String(format: "Deep Sea S01E%02d.mp4", number)
            entries.append(NetworkShareEntry(url: seasonEpisodeURL(number, name: name), name: name, kind: .media, size: Int64(380_000_000 + number * 9_000_000),
                                             modified: Date(timeIntervalSince1970: 1_700_000_000 + Double(number) * 86_400)))
        }
        return entries
    }

    /// Seeds a browser state with the season folder of Home WebDAV (Deep Sea, S01): 12 episodes and one folder.
    static func driveSeasonFolder(_ state: NASBrowserState, scenario: DriveSeasonScenario = .mixed, longNames: Bool = false, layout: DriveBrowserLayout = .grid,
                                  hover: Int? = nil, selected: [Int] = [], focused: Int? = nil, status: DrivePictureSessionStatus = DrivePictureSessionStatus(),
                                  footnote: String? = nil, historyOn: Bool = true) {
        FlayerPreferencesStore.shared.value.driveBrowserLayout = layout
        if !historyOn { FlayerPreferencesStore.shared.value.persistHistory = false }
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
        let entries = seasonEntries(longNames: longNames)
        func entryURL(_ number: Int) -> URL { entries[number].url }
        func still(_ number: Int, _ kind: DrivePictureKind = .onlineStill) -> DrivePictureState {
            .picture(DriveFakePictures.picture(kind, seed: "deep-sea-\(number)"))
        }
        var pictures: [URL: DrivePictureState] = [:]
        var watch: [String: DriveWatchState] = [:]
        for number in 1...12 {
            switch scenario {
            case .mixed:
                switch number {
                case 6, 7: pictures[entryURL(number)] = .loading
                case 8: pictures[entryURL(number)] = .noData
                case 9: pictures[entryURL(number)] = .generated(.failed(.timedOut))
                case 4, 5, 10, 11, 12: pictures[entryURL(number)] = still(number, .driveFrame)
                default: pictures[entryURL(number)] = still(number)
                }
            case .picturesLoading:
                pictures[entryURL(number)] = number > 6 ? .loading : still(number, .driveFrame)
            case .noData:
                pictures[entryURL(number)] = [3, 4].contains(number) ? .noData : still(number, .driveFrame)
            case .generated:
                pictures[entryURL(number)] = .generated(.frameReadingOff)
            case .readFailures:
                switch number {
                case 1, 2, 3: pictures[entryURL(number)] = still(number, .driveFrame)
                case 4, 5, 6, 7, 8: pictures[entryURL(number)] = .generated(.failed(.timedOut))
                case 9: pictures[entryURL(number)] = .noData
                case 10: pictures[entryURL(number)] = .generated(.failed(.budgetExhausted))
                default: pictures[entryURL(number)] = .generated(.failed(.unavailable))
                }
            }
        }
        for number in [1, 2] { watch[entryURL(number).absoluteString] = DriveWatchState(watched: true, duration: 1_440) }
        watch[entryURL(3).absoluteString] = DriveWatchState(position: 860, duration: 1_440)
        for number in 4...12 { watch[entryURL(number).absoluteString] = DriveWatchState(duration: scenario == .mixed && number > 5 && number < 8 ? nil : 1_440) }
        let path = [NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/")!))),
                    NASBrowserState.Crumb(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/Shows/Deep%20Sea/")!))),
                    NASBrowserState.Crumb(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: seasonBase)!)))]
        var titles: [Int: String] = [:]
        for (index, title) in seasonTitles.enumerated() { titles[index + 1] = title }
        state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: entries, driveRows: driveRows(), footnote: footnote, watchStates: watch,
                              pictureStatus: status, pictures: pictures, selected: Set(selected.map(entryURL)), hovered: hover.map(entryURL),
                              folderFacts: [entries[0].url: DriveFolderFacts(videoCount: 4, allWatched: false)], episodeTitles: titles,
                              failedPictures: scenario == .mixed ? 2 : (scenario == .readFailures ? 9 : 0),
                              folderBackdrops: scenario == .generated ? [:] : [entries[0].url: FlayerRenderDetail.backdrop(seed: 14)])
        state.snapshotFocused = focused.map(entryURL)
        state.recordsHistory = { historyOn }
    }

    /// The file names of the bracketed folder: group-style names in full-width brackets. The latin mode (`--sample-text latin`) writes them with
    /// ASCII brackets and English words (the pattern that decides season, episode and title is the same).
    static var bracketedFolderNames: [String] { SampleText.pick([
        "【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv", // l10n-ignore: synthetic snapshot fixture file name
        "【S01】【02】【海岸巡逻】【HEVC 3840×2160P FLAC】.mkv", // l10n-ignore: synthetic snapshot fixture file name
        "【S01】【03】【The Long Crossing Through Narrow Foggy Straits】【HEVC 2160P FLAC】.mkv", // l10n-ignore: synthetic snapshot fixture file name
        "【S01】【04】【灯塔值守】【HEVC 10bit FLAC】.mkv", // l10n-ignore: synthetic snapshot fixture file name
        "【S01】【05】【1080P】【HEVC】【A1B2C3D4】.mkv", // l10n-ignore: synthetic snapshot fixture file name
        "[S01][06][Harbor Signal][WEB-DL 1080p AAC].mkv",
        "【07】【雨夜值班与远海航标检修记录】【1080P FLAC】.mkv", // l10n-ignore: synthetic snapshot fixture file name
        "【1080P】【HEVC】【FLAC】.mkv", // l10n-ignore: synthetic snapshot fixture file name
    ], latin: [
        "[S01][01][Morning Muster][HEVC 3840x2160P FLAC].mkv",
        "[S01][02][Coast Patrol][HEVC 3840x2160P FLAC].mkv",
        "[S01][03][The Long Crossing Through Narrow Foggy Straits][HEVC 2160P FLAC].mkv",
        "[S01][04][Lighthouse Watch][HEVC 10bit FLAC].mkv",
        "[S01][05][1080P][HEVC][A1B2C3D4].mkv",
        "[S01][06][Harbor Signal][WEB-DL 1080p AAC].mkv",
        "[07][Rainy Night Duty and Offshore Beacon Maintenance Log][1080P FLAC].mkv",
        "[1080P][HEVC][FLAC].mkv",
    ]) }

    /// The name of the sample series folder in the breadcrumbs of the bracketed and the specials folder.
    static var sampleSeriesFolderName: String { SampleText.pick("样例剧集", latin: "Sample Series") }  // l10n-ignore

    /// The numbered specials folder's file names (numbers only, a tag only, a year only).
    static var numberedSpecialsNames: [String] { SampleText.pick(["01.mkv", "02.mkv", "03.mkv", "04.mkv", "【1080P】.mkv", "2006.mkv"], latin: ["01.mkv", "02.mkv", "03.mkv", "04.mkv", "[1080P].mkv", "2006.mkv"]) } // l10n-ignore: synthetic snapshot fixture file names

    /// Seeds a season folder of generic fully-bracketed file names with no online titles and frame reading off (look:F1).
    static func driveBracketedFolder(_ state: NASBrowserState) {
        FlayerPreferencesStore.shared.value.driveBrowserLayout = .grid
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
        let base = "https://dav.example.com/Shows/SampleSeries/S01/"
        let names = bracketedFolderNames
        var entries: [NetworkShareEntry] = []
        var pictures: [URL: DrivePictureState] = [:]
        var watch: [String: DriveWatchState] = [:]
        for (idx, name) in names.enumerated() {
            let url = URL(string: base + "file-\(idx + 1).mkv")!
            entries.append(NetworkShareEntry(url: url, name: name, kind: .media, size: Int64(2_400_000_000 + idx * 140_000_000),
                                             modified: Date(timeIntervalSince1970: 1_710_000_000 + Double(idx) * 86_400)))
            pictures[url] = .generated(.frameReadingOff)
            watch[url.absoluteString] = idx == 0 ? DriveWatchState(watched: true, duration: 1_440) : DriveWatchState(duration: 1_440)
        }
        let path = [
            NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/")!))),
            NASBrowserState.Crumb(title: sampleSeriesFolderName, target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/Shows/SampleSeries/")!))),
            NASBrowserState.Crumb(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: base)!))),
        ]
        state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: entries, driveRows: driveRows(),
                              watchStates: watch, pictures: pictures)
    }

    /// Seeds a Specials folder containing numeric-only names (01.mkv..04.mkv), a tag-only file, and a year-named file (look:F1).
    static func driveNumberedSpecialsFolder(_ state: NASBrowserState) {
        FlayerPreferencesStore.shared.value.driveBrowserLayout = .grid
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
        let base = "https://dav.example.com/Shows/SampleSeries/Specials/"
        let names = numberedSpecialsNames
        var entries: [NetworkShareEntry] = []
        var pictures: [URL: DrivePictureState] = [:]
        var watch: [String: DriveWatchState] = [:]
        for (idx, name) in names.enumerated() {
            let url = URL(string: base + "sp-\(idx + 1).mkv")!
            entries.append(NetworkShareEntry(url: url, name: name, kind: .media, size: Int64(680_000_000 + idx * 45_000_000),
                                             modified: Date(timeIntervalSince1970: 1_710_000_000 + Double(idx) * 86_400)))
            pictures[url] = .generated(.frameReadingOff)
            watch[url.absoluteString] = DriveWatchState(duration: 900)
        }
        let path = [
            NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/")!))),
            NASBrowserState.Crumb(title: sampleSeriesFolderName, target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/Shows/SampleSeries/")!))),
            NASBrowserState.Crumb(title: "Specials", target: .remote(RemoteDriveFolder(url: URL(string: base)!))),
        ]
        state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: entries, driveRows: driveRows(),
                              watchStates: watch, pictures: pictures)
    }

    // MARK: A folder of 2 400 entries (spec 8)

    /// 2 400 clips with generated pictures only (no picture is made or read), seeded and scrolled to the middle.
    static func driveManyFolder(_ state: NASBrowserState, layout: DriveBrowserLayout = .grid) {
        FlayerPreferencesStore.shared.value.driveBrowserLayout = layout
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
        let folder = "https://dav.example.com/Archive/Clips/"
        let entries = (1...2_400).map { number -> NetworkShareEntry in
            let name = String(format: "Archive Clip %04d.mp4", number)
            return NetworkShareEntry(url: URL(string: folder + name.replacingOccurrences(of: " ", with: "%20"))!, name: name, kind: .media, size: Int64(120_000_000 + number * 20_000),
                                     modified: Date(timeIntervalSince1970: 1_650_000_000 + Double(number) * 3_600))
        }
        var pictures: [URL: DrivePictureState] = [:]
        var watch: [String: DriveWatchState] = [:]
        for (index, entry) in entries.enumerated() {
            pictures[entry.url] = .generated(.frameReadingOff)
            if index % 5 == 0 { watch[entry.url.absoluteString] = DriveWatchState(watched: true, duration: 600) }
            if index % 17 == 3 { watch[entry.url.absoluteString] = DriveWatchState(position: 200, duration: 600) }
        }
        let path = [NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/")!))),
                    NASBrowserState.Crumb(title: "Archive", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/Archive/")!))),
                    NASBrowserState.Crumb(title: "Clips", target: .remote(RemoteDriveFolder(url: URL(string: folder)!)))]
        state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: entries, driveRows: driveRows(), footnote: nil,
                              watchStates: watch, pictureStatus: DrivePictureSessionStatus(driveReadsFinished: 18, driveReadsTotal: 60, bytesRead: 21_400_000),
                              pictures: pictures)
        state.snapshotScrollTarget = entries[1_200 + (layout == .grid ? 2 : 0)].url
    }

    // MARK: Stages

    /// The page host: the home column with the browser page selected.
    static func drivePageStage(_ env: FlayerRenderEnv, accounts: Bool = true, configureSession: (FlayerSession) -> Void = { _ in },
                               seed: (NASBrowserState) -> Void) -> FlayerRenderBuilt {
        var built = homeStage(env, .many) { session in
            // After the stage's reset: the fixture accounts, then the seeded browser (it reads them for its drive rows).
            if accounts {
                driveFixtureAccounts()
            } else {
                var prefs = FlayerPreferences()
                prefs.onlinePosterNoticeDismissed = true
                prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
                FlayerPreferencesStore.shared.value = prefs
            }
            let state = driveState(session)
            seed(state)
            session.driveBrowser = state
            session.ui.navigation.select(.drives)
            configureSession(session)
        }
        built.notes.append("The page host of the drive browser on the home stage; fixture servers, shares and files, no network or mounted volume was used.")
        return built
    }

    /// The panel host over the playing video.
    static func driveOverlayStage(_ env: FlayerRenderEnv, accounts: Bool = true, seed: (NASBrowserState) -> Void) -> FlayerRenderBuilt {
        var built = mainStage(env, .playing) { session in
            if accounts {
                driveFixtureAccounts()
            } else {
                var prefs = FlayerPreferences()
                prefs.onlinePosterNoticeDismissed = true
                prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
                FlayerPreferencesStore.shared.value = prefs
            }
            let state = driveState(session)
            seed(state)
            session.driveBrowser = state
            session.ui.overlay = .nasBrowser
        }
        built.notes.append("The panel host of the drive browser over the playing video; fixture data only.")
        return built
    }

    /// Home WebDAV, folder `Movies`, five entries.
    static func driveWebDAVFolder(_ state: NASBrowserState, files: [NetworkShareEntry]? = nil, phase: DriveListingPhase = .idle, loading: Bool = false,
                                  filter: String = "", disconnected: Bool = false, status: DrivePictureSessionStatus = DrivePictureSessionStatus(),
                                  footnote: String? = nil, watchStates: [String: DriveWatchState]? = nil) {
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
        let listed = files ?? driveEntries([("Documentaries", .folder, nil), ("Alpine Trail 4K.mkv", .media, 8_400_000_000), ("Deep Sea S01E03.mp4", .media, 1_900_000_000),
                                              ("Deep Sea S01E03.zh.srt", .subtitle, 62_000), ("Lecture 12.mp4", .media, 640_000_000)])
        let path = [NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/")!))),
                    NASBrowserState.Crumb(title: "Movies", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/Movies/")!)))]
        var watch: [String: DriveWatchState] = [:]
        if files == nil {
            watch[URL(string: "https://dav.example.com/Movies/Deep%20Sea%20S01E03.mp4")!.absoluteString] = DriveWatchState(watched: true)
            watch[URL(string: "https://dav.example.com/Movies/Lecture%2012.mp4")!.absoluteString] = DriveWatchState(position: 200, duration: 640)
        }
        state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: listed, driveRows: driveRows(), footnote: footnote, phase: phase, loading: loading,
                              disconnected: disconnected, watchStates: watchStates ?? watch, pictureStatus: status, filter: filter)
    }

    /// The library's pictures of the drives: invented films, drawn into files of the scene.
    @MainActor struct DriveArtFixture {
        let posters: [URL], still: URL

        init?(_ env: FlayerRenderEnv) {
            guard let folder = try? env.fixture.homeFixture().pictures.appendingPathComponent("drives", isDirectory: true) else { return nil }
            let names = ["雾港的回声", "时轨之门", "星环战记", "晴空物语", "红砂", "霓虹渡口"] // l10n-ignore: synthetic snapshot fixture films
            posters = zip(FlayerRenderTileArt.Film.allCases, names).map { film, name in
                FlayerRenderTileArt.write(FlayerRenderTileArt.poster(film, title: name), to: folder.appendingPathComponent("poster-\(film.rawValue).jpg"))
            }
            still = FlayerRenderTileArt.write(FlayerRenderTileArt.still(.lighthouse), to: folder.appendingPathComponent("still.jpg"))
        }

        /// By the order of the catalogue: three films, one still, nothing known, two films, a media server.
        func sources(_ state: NASBrowserState, _ rows: [NASBrowserState.DriveRow]) -> [String: NASBrowserState.SourcePicture] {
            let preferences = FlayerPreferencesStore.shared.value
            let items = DriveSourceCatalog.groups(driveRows: rows, shares: preferences.smbShares, mountedShares: [], volumes: [], servers: preferences.mediaServers).flatMap(\.items)
            let pictures: [NASBrowserState.SourcePicture] = [.films(.init(posters: Array(posters[0..<3]))), .films(.init(still: still)), .none, .films(.init(posters: Array(posters[3..<5]))), .none]
            return Dictionary(uniqueKeysWithValues: zip(items.map(\.id), pictures))
        }
    }

    private static func rootPage(_ name: String, size: CGSize? = nil, note: String, prepare: @escaping () -> Void = {}, starting: Set<String> = [],
                                 quark: @escaping () -> RemoteDriveAvailability = { .ready }) -> FlayerRenderSurface {
        func build(_ env: FlayerRenderEnv) -> FlayerRenderBuilt {
            var built = drivePageStage(env) { state in
                prepare()
                let rows = driveRows(quark: quark())
                state.seedForSnapshot(selection: nil, driveRows: rows, startingDrives: starting, sourceFilms: DriveArtFixture(env)?.sources(state, rows))
            }
            built.notes.append(note)
            return built
        }
        guard let size else { return .init(name: name, group: "drives", usesWindowSize: true) { build($0) } }
        return .init(name: name, group: "drives", size: size) { build($0) }
    }

    /// The seasons of one series side by side: one picture, and on each the season it is.
    static func driveFolderOfSeasons(_ state: NASBrowserState, _ art: DriveArtFixture?, layout: DriveBrowserLayout = .grid) {
        FlayerPreferencesStore.shared.value.driveBrowserLayout = layout
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0], base = URL(string: "https://dav.example.com/")!
        let series = SampleText.pick("星环战记", latin: "Star Ring Saga"), folder = base.appendingPathComponent(series, isDirectory: true) // l10n-ignore: synthetic snapshot fixture folders
        let names = SampleText.pick(["星环战记 第1季", "星环战记 第2季", "星环战记 第3季", "星环战记 第4季", "特别篇"], // l10n-ignore: synthetic snapshot fixture folders
                                    latin: ["Star Ring Saga S01", "Star Ring Saga S02", "Star Ring Saga S03", "Star Ring Saga S04", "Specials"])
        let entries = names.map { NetworkShareEntry(url: folder.appendingPathComponent($0, isDirectory: true), name: $0, kind: .folder, size: nil, modified: nil) }
        // Four on the bright poster, where the words are hardest to read, and the specials on the still.
        let answers = entries.enumerated().map { index, entry in
            (entry.url, DriveFolderArt.Answer(still: index == 4 ? art?.still : nil, posters: index == 4 ? [] : [art?.posters[2]].compactMap { $0 }, season: index == 4 ? 0 : index + 1))
        }
        state.seedForSnapshot(selection: .drive(server.driveID), path: [.init(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: base))), .init(title: series, target: .remote(RemoteDriveFolder(url: folder)))],
                              files: entries, driveRows: driveRows(), folderFilms: Dictionary(uniqueKeysWithValues: answers))
    }

    private static func seasonsPage(_ name: String, layout: DriveBrowserLayout, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env) { driveFolderOfSeasons($0, DriveArtFixture(env), layout: layout) }
            built.notes.append(note)
            return built
        }
    }

    /// A folder that holds nothing but folders: four with a picture, two without, one watched to the end. `deep`: six levels down.
    static func driveFolderOfFolders(_ state: NASBrowserState, _ art: DriveArtFixture?, layout: DriveBrowserLayout, deep: Bool = false, hover: Int? = nil) {
        FlayerPreferencesStore.shared.value.driveBrowserLayout = layout
        let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
        let names = SampleText.pick(["星环战记", "周末片单", "旅行录像", "壁纸", "文档", "雾港的回声"], // l10n-ignore: synthetic snapshot fixture folders
                                    latin: ["Star Ring Saga", "Weekend List", "Travel Clips", "Wallpapers", "Documents", "Harbor Echo"])
        let levels = SampleText.pick(["影片", "按地区整理的收藏", "华语", "雾港的回声 全部版本与花絮", "导演剪辑版"], // l10n-ignore: synthetic snapshot fixture folders
                                     latin: ["Films", "Collection by region", "Asia", "Harbor Echo all versions and extras", "Director's cut"])
        let base = URL(string: "https://dav.example.com/")!
        var path = [NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: base)))], folder = base
        for level in deep ? levels : [levels[0]] {
            folder = folder.appendingPathComponent(level, isDirectory: true)
            path.append(NASBrowserState.Crumb(title: level, target: .remote(RemoteDriveFolder(url: folder))))
        }
        let entries = names.map { NetworkShareEntry(url: folder.appendingPathComponent($0, isDirectory: true), name: $0, kind: .folder, size: nil, modified: nil) }
        // One film with a still, three films, two films, nothing twice, and one film whose poster is all there is.
        var films: [URL: DriveFolderArt.Answer] = [:]
        if let art {
            films = [entries[0].url: .init(still: art.still), entries[1].url: .init(posters: [art.posters[1], art.posters[3], art.posters[5]]), entries[2].url: .init(posters: Array(art.posters[3..<5])),
                     entries[5].url: .init(posters: [art.posters[0]])]
        }
        state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: entries, driveRows: driveRows(), hovered: hover.map { entries[$0].url },
                              folderFacts: [entries[0].url: DriveFolderFacts(videoCount: 1, allWatched: false), entries[1].url: DriveFolderFacts(videoCount: 12, allWatched: false),
                                            entries[5].url: DriveFolderFacts(videoCount: 4, allWatched: true)],
                              folderFilms: films)
    }

    private static func foldersPage(_ name: String, layout: DriveBrowserLayout, size: CGSize? = nil, deep: Bool = false, hover: Int? = nil, textSize: FlayerTextSize? = nil,
                                    note: String) -> FlayerRenderSurface {
        func build(_ env: FlayerRenderEnv) -> FlayerRenderBuilt {
            var built = drivePageStage(env) { state in
                if let textSize { FlayerPreferencesStore.shared.value.interfaceTextSize = textSize }
                driveFolderOfFolders(state, DriveArtFixture(env), layout: layout, deep: deep, hover: hover)
            }
            built.notes.append(note)
            return built
        }
        guard let size else { return .init(name: name, group: "drives", usesWindowSize: true) { build($0) } }
        return .init(name: name, group: "drives", size: size) { build($0) }
    }

    private static func page(_ name: String, note: String? = nil, accounts: Bool = true,
                             seed: @escaping (NASBrowserState) -> Void) -> FlayerRenderSurface {
        .init(name: name, group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env, accounts: accounts, seed: seed)
            if let note { built.notes.append(note) }
            return built
        }
    }

    private static func quarkState(_ state: NASBrowserState, availability: RemoteDriveAvailability = .ready, issue: RemoteDriveIssue? = nil,
                                   files: [NetworkShareEntry] = [], footnote: String? = nil) {
        let root = RemoteDriveFolder(url: URL(string: "http://127.0.0.1:8686/")!)
        state.seedForSnapshot(selection: .drive("quarkfs"), path: issue == nil ? [.init(title: FL("夸克网盘（QuarkFS）"), target: .remote(root))] : [],
                              files: files, driveRows: driveRows(quark: availability), footnote: footnote, driveIssue: issue)
    }

    private static func quarkPage(_ state: String, note: String, issue: @escaping () -> RemoteDriveIssue?, availability: RemoteDriveAvailability? = nil,
                                  listing: Bool = false, quarkFSVersion: String? = nil) -> FlayerRenderSurface {
        page("drives-quarkfs-" + state, note: note) { browser in
            let problem = issue()
            quarkState(browser, availability: availability ?? .ready, issue: problem,
                       files: listing ? quarkEntries([("Documentaries", .folder, nil), ("Alpine Trail 4K.mkv", .media, 8_400_000_000),
                                                      ("Deep Sea S01E03.mp4", .media, 1_900_000_000), ("Deep Sea S01E03.zh.srt", .subtitle, 62_000)]) : [],
                       footnote: listing && QuarkFSBridge.hasLargeFileLimitation(quarkFSVersion) ? QuarkFSBridge.limitationFootnote : nil)
        }
    }

    // MARK: Detail page of a drive item (spec 5)

    enum DriveDetailScene {
        /// Episode 3 of a matched series: stills, names, the clicked row outlined.
        case series
        /// A matched film: cast and information sections visible directly below the card.
        case film
        /// A file the parser does not recognise: generated poster, the frame as ground, facts and the sidecar line.
        case unmatched
        /// The drive sent no data for the clicked file: the notice above the card.
        case noData
        /// The history is off: marking is disabled and the overview says why.
        case historyOff
        /// Drive series page with a discovered related-series group and a discovered film unit (fix3).
        case seriesUnits
    }

    private static var deepSeaOverview: String {
        SampleText.pick("一艘科考船在深海里停留了三十天，船员们在仪器的低鸣和潮水的节奏里，慢慢发现这片海并不像海图上画得那样安静。",  // l10n-ignore
                        latin: "A research ship spends thirty days over the deep sea, and between the low hum of its instruments and the rhythm of the tide the crew slowly finds that this water is not as quiet as the charts suggest.")
    }
    private static var platformSevenOverview: String {
        SampleText.pick("一座建在远海的七号观测平台迎来了最后一个冬季，值班工程师在无线电断断续续的夜里重新拼凑出十年前留下的记录。",  // l10n-ignore
                        latin: "Observation Platform Seven, built far out at sea, faces its last winter, and on nights of broken radio the engineer on duty pieces together the records left behind ten years ago.")
    }

    static var deepSeaCast: [(String, String)] { SampleText.pick([
        ("陈汐", "林舟"), ("周衡", "沈默"), ("许岚", "声呐员"), ("宋远", "副船长"), ("陆宁", "海洋学者"), ("白辰", "轮机长"),  // l10n-ignore
    ], latin: [
        ("Marin Kessel", "Leif Arden"), ("Hollis Crane", "Sam Rowe"), ("Ines Varga", "Sonar Operator"), ("Tobias Rune", "First Mate"),
        ("Elin Maddox", "Oceanographer"), ("Corin Blythe", "Chief Engineer"),
    ]) }
    static var platformSevenCast: [(String, String)] { SampleText.pick([
        ("顾遥", "气象官"), ("江越", "值班工程师"), ("林栖", "通讯主管"), ("唐颂", "后勤官"), ("叶青", "声学技师"), ("韩序", "船长"),  // l10n-ignore
    ], latin: [
        ("Yara Quill", "Weather Officer"), ("Jasper Lund", "Duty Engineer"), ("Linnea Voss", "Head of Comms"), ("Dorian Fell", "Supply Officer"),
        ("Hana Ostrow", "Acoustics Technician"), ("Hugo Sable", "Captain"),
    ]) }

    /// The matched details of the film page of the drive browser (`platformSevenOverview`, cast and the like are invented).
    static func driveFilmDetails() -> TMDBTitleDetails {
        var details = TMDBTitleDetails()
        details.title = "Platform Seven"
        details.originalTitle = "Platform Seven: Winter Log"
        details.overview = platformSevenOverview
        details.releaseDate = "2020-09-18"
        details.runtimeMinutes = 108
        details.genres = [TMDBGenre(id: 1, name: SampleText.pick("剧情", latin: "Drama")), TMDBGenre(id: 2, name: SampleText.pick("悬疑", latin: "Mystery"))]  // l10n-ignore
        details.directors = [TMDBPerson(id: 1, name: SampleText.pick("沈知行", latin: "Julian Thorne"), profile: nil)]  // l10n-ignore
        details.productionCountries = [TMDBProductionCountry(code: "NO", name: SampleText.pick("挪威", latin: "Norway"))]  // l10n-ignore
        details.cast = platformSevenCast.enumerated().map { index, member in
            TMDBCastMember(id: index, name: member.0, character: member.1,
                           profile: index == 3 ? nil : TMDBDetailImage(kind: .profile, path: "/drive-film-person\(index).jpg"))
        }
        return details
    }

    /// The matched details of the series page of the drive browser.
    static func driveSeriesDetails() -> TMDBTitleDetails {
        var details = TMDBTitleDetails()
        details.title = "Deep Sea"
        details.originalTitle = "Deep Sea: Pelagic"
        details.overview = deepSeaOverview
        details.releaseDate = "2023-04-12"
        details.runtimeMinutes = 24
        details.genres = [TMDBGenre(id: 1, name: SampleText.pick("纪录", latin: "Documentary")), TMDBGenre(id: 2, name: SampleText.pick("自然", latin: "Nature"))]  // l10n-ignore
        details.creators = [TMDBPerson(id: 1, name: SampleText.pick("许岚", latin: "Ines Varga"), profile: nil)]  // l10n-ignore
        details.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
        details.cast = deepSeaCast.enumerated().map { index, member in
            TMDBCastMember(id: index, name: member.0, character: member.1,
                           profile: index == 3 ? nil : TMDBDetailImage(kind: .profile, path: "/drive-person\(index).jpg"))
        }
        return details
    }

    /// Opens the detail page on a fixture folder: the folder is seeded first (its watch states, entries, drive), then the page is opened on one
    /// of its files and the settled reading the page photographs is built from the page's own reading of the listing.
    static func driveDetail(_ state: NASBrowserState, scene: DriveDetailScene, scrolled: Bool = false, scrollTargetID: String? = nil, longFolder: Bool = false) {
        switch scene {
        case .series, .noData, .historyOff:
            driveSeasonFolder(state, historyOn: scene != .historyOff)
        case .seriesUnits:
            let driveID = FlayerPreferencesStore.shared.value.webDAVServers.first?.driveID ?? "webdav-snapshot"
            let rootBase = "https://dav.example.com/"
            let animeBase = "https://dav.example.com/Anime/"
            let seriesBase = "https://dav.example.com/Anime/ChronoGate2011/"
            let s01Base = "https://dav.example.com/Anime/ChronoGate2011/S01/"
            let s01Entries = driveEntries([
                ("【S01】【01】【开端】【HEVC 1080p FLAC】.mkv", .media, 1_450_000_000),  // l10n-ignore
                ("【S01】【02】【遭遇】【HEVC 1080p FLAC】.mkv", .media, 1_480_000_000),  // l10n-ignore
                ("【S01】【03】【潮汐】【HEVC 1080p FLAC】.mkv", .media, 1_420_000_000),  // l10n-ignore
                ("【S01】【04】【回波】【HEVC 1080p FLAC】.mkv", .media, 1_510_000_000),  // l10n-ignore
            ], base: s01Base)
            let path = [
                NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: rootBase)!))),
                NASBrowserState.Crumb(title: SampleText.pick("动漫", latin: "Anime"), target: .remote(RemoteDriveFolder(url: URL(string: animeBase)!))),  // l10n-ignore
                NASBrowserState.Crumb(title: SampleText.pick("（2011）时轨之门", latin: "(2011) Chrono Gate"), target: .remote(RemoteDriveFolder(url: URL(string: seriesBase)!))),  // l10n-ignore
                NASBrowserState.Crumb(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: s01Base)!))),
            ]
            let played = Date(timeIntervalSince1970: 1_799_000_000)
            let s01States: [String: DriveWatchState] = [
                s01Entries[0].url.absoluteString: DriveWatchState(watched: true, position: 0, duration: 1_440, lastPlayed: played, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 2),
                s01Entries[1].url.absoluteString: DriveWatchState(watched: false, position: 600, duration: 1_440, lastPlayed: played, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 2),
                s01Entries[2].url.absoluteString: DriveWatchState(watched: false, position: 0, duration: 1_440, lastPlayed: nil, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 2),
                s01Entries[3].url.absoluteString: DriveWatchState(watched: false, position: 0, duration: 1_440, lastPlayed: nil, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 2),
            ]
            state.seedForSnapshot(selection: .drive(driveID), path: path, files: s01Entries, driveRows: driveRows(), watchStates: s01States)
        case .film:
            let filmURL = URL(string: "https://dav.example.com/Movies/Platform%20Seven%20(2020).mkv")!
            let facts = DriveWatchState(duration: 6_480, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 1)
            driveWebDAVFolder(state,
                              files: driveEntries([("Platform Seven (2020).mkv", .media, 4_800_000_000),
                                                   ("Platform Seven (2020).zh.srt", .subtitle, 54_000)]),
                              watchStates: [filmURL.absoluteString: facts])
        case .unmatched:
            let server = FlayerPreferencesStore.shared.value.webDAVServers[0]
            let folderBase = "https://dav.example.com/Deep%20Sea/"
            let listed = driveEntries([("Deep Sea S01E03.mp4", .media, 1_900_000_000),
                                       ("Deep Sea S01E03.zh.srt", .subtitle, 62_000),
                                       ("Lecture 12.mp4", .media, 640_000_000)], base: folderBase)
            let path = [NASBrowserState.Crumb(title: "Home WebDAV", target: .remote(RemoteDriveFolder(url: URL(string: "https://dav.example.com/")!))),
                        NASBrowserState.Crumb(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: folderBase)!)))]
            let facts = DriveWatchState(duration: 1_440, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 1)
            state.seedForSnapshot(selection: .drive(server.driveID), path: path, files: listed, driveRows: driveRows(),
                                  watchStates: [listed[0].url.absoluteString: facts])
        }
        let clicked: NetworkShareEntry
        switch scene {
        case .film, .unmatched, .seriesUnits: clicked = state.files[0]
        case .series, .noData, .historyOff: clicked = state.files[3]
        }
        if longFolder, let last = state.path.last {
            // The back pill carries the folder's name: a long one, with the parts the pill must shorten from the middle.
            state.path[state.path.count - 1] = NASBrowserState.Crumb(title: longFolderName, target: last.target)
        }
        guard let binding = state.showDetailForSnapshot(clicked) else { return }
        var fixture = TitleDetailFixture(local: binding.local, enrichment: nil)
        switch scene {
        case .film:
            let details = driveFilmDetails()
            fixture.enrichment = .ready(details, freshness: .fresh)
            fixture.poster = FlayerRenderImages.poster(seed: 23, size: NSSize(width: 360, height: 540), playMark: false)
            fixture.tmdbBackdrop = FlayerRenderDetail.backdrop(seed: 21)
            fixture.backdrop = FlayerRenderDetail.backdrop(seed: 21)
            for (index, member) in details.cast.enumerated() {
                if let profile = member.profile {
                    fixture.images[profile] = FlayerRenderImages.poster(seed: index + 27, size: NSSize(width: 144, height: 144), playMark: false)
                }
            }
        case .series, .noData, .historyOff:
            let details = driveSeriesDetails()
            fixture.enrichment = scene == .historyOff ? .none(.historyOff) : .ready(details, freshness: .fresh)
            if scene != .historyOff {
                fixture.seasons[1] = TMDBSeasonDetails(seasonNumber: 1, name: nil, overview: nil, airDate: nil, poster: nil, episodes: seasonTitles.enumerated().map {
                    TMDBEpisodeDetails(number: $0.offset + 1, name: $0.element, overview: nil, airDate: nil, runtimeMinutes: nil, still: nil)
                })
                fixture.poster = FlayerRenderImages.poster(seed: 9, size: NSSize(width: 360, height: 540), playMark: false)
                fixture.tmdbBackdrop = FlayerRenderDetail.backdrop(seed: 6)
                for (index, member) in details.cast.enumerated() {
                    if let profile = member.profile {
                        fixture.images[profile] = FlayerRenderImages.poster(seed: index + 15, size: NSSize(width: 144, height: 144), playMark: false)
                    }
                }
            }
            if scene != .noData { fixture.backdrop = FlayerRenderDetail.backdrop(seed: 6) }
            for file in binding.local.files {
                fixture.frames[file.url] = FlayerRenderImages.poster(seed: Int(file.id % 40) + 9, size: NSSize(width: 320, height: 180), playMark: false)
            }
            fixture.selectedSeason = .numbered(1)
            fixture.driveNoData = scene == .noData
        case .unmatched:
            fixture.backdrop = FlayerRenderDetail.backdrop(seed: 11)
            if let file = binding.pinnedFile { fixture.frames[file.url] = FlayerRenderDetail.backdrop(seed: 11) }
        case .seriesUnits:
            let seriesName = SampleText.pick("时轨之门", latin: "Chrono Gate")  // l10n-ignore
            let relatedName = SampleText.pick("时轨之门 0", latin: "Chrono Gate 0")  // l10n-ignore
            let fogFolder = SampleText.pick("雾港的回声", latin: "Echo of Fog Harbor")  // l10n-ignore
            let fogFilmTitle = SampleText.pick("时轨之门：雾港的回声", latin: "Chrono Gate: Echo of Fog Harbor")  // l10n-ignore
            let played = Date(timeIntervalSince1970: 1_799_050_000)
            let tech = TitleDetailTechnicalFacts(container: "mkv", videoCodec: "HEVC", audioCodec: "FLAC",
                                                 resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2)
            let relEpNames = SampleText.pick(["零点的回响", "闭环曲线", "冬港潮汐表", "雾钟的刻度"],  // l10n-ignore
                                             latin: ["Echo at Zero", "Closed Loop Curve", "Winter Harbor Tide Chart", "Ticks of the Fog Bell"])
            let relEpOverviews = SampleText.pick([
                "海雾尚未散去的清晨，记录员在港口档案室翻出了一盘没有编号的磁带。",  // l10n-ignore
                "老式潮表终端首次通电，显示屏上跳出了三年前停运灯塔的读数。",  // l10n-ignore
                "冬夜的值班室里风声渐紧，一封没有署名的电报从旧线路传了进来。",  // l10n-ignore
                "搭档把两份互不相符的航海日志摆上桌面，要求重新核对去年的封港日期。",  // l10n-ignore
            ], latin: [
                "On a foggy morning, the archivist pulls an unnumbered magnetic tape from the harbor vault.",
                "The old tide-chart terminal powers on and displays readings from a lighthouse shut down three years earlier.",
                "Wind rattles the winter watch room as an unsigned telegraph arrives over a retired line.",
                "A partner spreads two mismatched ship logs across the desk and asks to verify last year's harbor closure.",
            ])
            let zeroBase = "https://dav.example.com/Anime/ChronoGate2011/0/"
            var relEpisodes: [TitleDetailFile] = []
            for n in 1...4 {
                let url = URL(string: "\(zeroBase)ep0\(n).mkv")!
                relEpisodes.append(TitleDetailFile(
                    id: -4100 - Int64(n),
                    url: url,
                    title: String(format: "[%02d]%@.mkv", n, relEpNames[n - 1]),
                    season: 1,
                    episode: n,
                    episodeTitle: relEpNames[n - 1],
                    duration: 1_440,
                    resumePosition: n == 2 ? 720 : 0,
                    watched: n == 1,
                    lastPlayed: n <= 2 ? played : nil,
                    technical: tech,
                    frameThumbnailFile: n == 3 ? nil : url
                ))
            }
            let relatedGroup = TitleDetailRelatedSeries(
                key: "0",
                folderName: "0",
                compositeKey: "时轨之门0",  // l10n-ignore
                compositeTitle: relatedName,
                tmdbSeriesID: "9102",
                matchedTitle: relatedName,
                matchedYear: 2018,
                folderURL: URL(string: zeroBase)!,
                episodes: relEpisodes
            )
            let fogURL = URL(string: "https://dav.example.com/Anime/ChronoGate2011/fog/01.mkv")!
            let fogFile = TitleDetailFile(
                id: -4201,
                url: fogURL,
                title: "01.mkv",
                duration: 5_400,
                resumePosition: 0,
                watched: false,
                technical: tech,
                frameThumbnailFile: fogURL
            )
            let filmUnit = TitleDetailMemberFilm(
                id: "drive-unit-fog",
                file: fogFile,
                files: [fogFile],
                lockedTMDBMovieID: "7001",
                matchedTitle: fogFilmTitle,
                matchedYear: 2013,
                descriptor: .init(subtitle: fogFolder),
                unitFolderName: fogFolder
            )
            let localWithUnits = TitleDetailLocal(
                titleKey: binding.local.titleKey,
                displayTitle: seriesName,
                year: 2011,
                kind: .series,
                files: binding.local.files,
                preferredFileID: binding.local.playbackFile?.id,
                pinnedFileID: binding.local.pinnedFileID,
                isDrive: true,
                films: [filmUnit],
                relatedSeries: [relatedGroup],
                fileExists: { _ in true }
            )

            let animGenre = TMDBGenre(id: 16, name: SampleText.pick("动画", latin: "Animation"))  // l10n-ignore
            let sciGenre = TMDBGenre(id: 878, name: SampleText.pick("科幻", latin: "Sci-Fi"))  // l10n-ignore
            let mysGenre = TMDBGenre(id: 9648, name: SampleText.pick("悬疑", latin: "Mystery"))  // l10n-ignore
            let creator = TMDBPerson(id: 70, name: SampleText.pick("顾临海", latin: "Caleb Mercer"), profile: nil)  // l10n-ignore
            let relCreator = TMDBPerson(id: 71, name: SampleText.pick("江观潮", latin: "Owen Halstead"), profile: nil)  // l10n-ignore

            var parentTMDB = TMDBTitleDetails()
            parentTMDB.title = seriesName
            parentTMDB.originalTitle = "Chrono Gate"
            parentTMDB.originalLanguage = "ja"
            parentTMDB.overview = SampleText.pick(
                "在临海旧城的一座气象观测塔里，几名修补旧式钟摆仪器的研究员意外记录到了一段来自潮汐之外的回波。",  // l10n-ignore
                latin: "Inside a coastal observatory tower, researchers repairing pendulum instruments pick up an echo from beyond the tide."
            )
            parentTMDB.runtimeMinutes = 24
            parentTMDB.releaseDate = "2011-07-08"
            parentTMDB.genres = [animGenre, sciGenre, mysGenre]
            parentTMDB.creators = [creator]
            parentTMDB.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
            parentTMDB.seasons = [TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2011-07-08", episodeCount: 24, poster: nil)]
            parentTMDB.cast = deepSeaCast.enumerated().map { idx, entry in
                TMDBCastMember(id: 500 + idx, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/drive-unit-person\(idx).jpg"))
            }

            let relPoster = TMDBDetailImage(kind: .poster, path: "/drive-rel0-poster.jpg")
            let relBackdrop = TMDBDetailImage(kind: .backdrop, path: "/drive-rel0-backdrop.jpg")
            var relTMDB = TMDBTitleDetails()
            relTMDB.title = relatedName
            relTMDB.originalTitle = "Chrono Gate 0"
            relTMDB.originalLanguage = "ja"
            relTMDB.overview = SampleText.pick(
                "未能重启观测塔的那条冬日支线。离开钟表工坊的记录员在港口档案室里整理旧胶卷，直到一台能复原失落潮表的终端重新亮起。",  // l10n-ignore
                latin: "On the winter branch where the tower stayed dark, the archivist sorts old harbor reels until a tide-chart terminal powers back on."
            )
            relTMDB.runtimeMinutes = 24
            relTMDB.releaseDate = "2018-09-14"
            relTMDB.genres = [animGenre, sciGenre, mysGenre]
            relTMDB.creators = [relCreator]
            relTMDB.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
            relTMDB.poster = relPoster
            relTMDB.backdrop = relBackdrop
            relTMDB.seasons = [TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2018-09-14", episodeCount: 4, poster: relPoster)]
            relTMDB.cast = deepSeaCast.enumerated().map { idx, entry in
                TMDBCastMember(id: 600 + idx, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/drive-unit-person\(idx).jpg"))
            }

            let fogPoster = TMDBDetailImage(kind: .poster, path: "/drive-fog-poster.jpg")
            var fogTMDB = TMDBTitleDetails()
            fogTMDB.title = fogFilmTitle
            fogTMDB.originalTitle = "Chrono Gate: Echo of Fog Harbor"
            fogTMDB.overview = SampleText.pick(
                "港口的基准时钟恢复运转一年后，大雾笼罩的防波堤上再次传来了熟悉的报时声。",  // l10n-ignore
                latin: "A year after the harbor clock steadies, a familiar chime drifts across the fog-bound breakwater."
            )
            fogTMDB.releaseDate = "2013-11-03"
            fogTMDB.runtimeMinutes = 90
            fogTMDB.poster = fogPoster
            fogTMDB.genres = [animGenre, sciGenre]

            let relSeason1 = TMDBSeasonDetails(
                seasonNumber: 1,
                name: nil,
                overview: relTMDB.overview,
                airDate: "2018-09-14",
                poster: relPoster,
                episodes: (1...4).map { n in
                    TMDBEpisodeDetails(
                        number: n,
                        name: relEpNames[n - 1],
                        overview: relEpOverviews[n - 1],
                        airDate: String(format: "2018-09-%02d", 3 + n),
                        runtimeMinutes: 24,
                        still: n == 3 ? nil : TMDBDetailImage(kind: .still, path: "/drive-rel0-still\(n).jpg")
                    )
                }
            )

            var unitFixture = TitleDetailFixture(local: localWithUnits, enrichment: .ready(parentTMDB, freshness: .fresh))
            unitFixture.poster = FlayerRenderImages.poster(seed: 19, size: NSSize(width: 360, height: 540), playMark: false)
            unitFixture.backdrop = FlayerRenderDetail.backdrop(seed: 14)
            unitFixture.tmdbBackdrop = FlayerRenderDetail.backdrop(seed: 14)
            unitFixture.relatedDetails = ["0": relTMDB]
            unitFixture.relatedEnrichments = ["0": .ready(relTMDB, freshness: .fresh)]
            unitFixture.relatedSeasonData = ["0": [1: relSeason1]]
            unitFixture.filmDetails = ["7001": fogTMDB]
            unitFixture.selectedSeason = .related(key: "0")
            if let relPoster { unitFixture.images[relPoster] = FlayerRenderImages.poster(seed: 31, size: NSSize(width: 360, height: 540), playMark: false) }
            if let relBackdrop { unitFixture.images[relBackdrop] = FlayerRenderDetail.backdrop(seed: 22) }
            if let fogPoster { unitFixture.images[fogPoster] = FlayerRenderImages.poster(seed: 25, size: NSSize(width: 360, height: 540), playMark: false) }
            for idx in 0..<deepSeaCast.count {
                if let profile = TMDBDetailImage(kind: .profile, path: "/drive-unit-person\(idx).jpg") {
                    unitFixture.images[profile] = FlayerRenderImages.poster(seed: idx + 15, size: NSSize(width: 144, height: 144), playMark: false)
                }
            }
            for ep in relSeason1.episodes {
                if let still = ep.still {
                    unitFixture.images[still] = FlayerRenderImages.poster(seed: ep.number * 7 + 11, size: NSSize(width: 320, height: 180), playMark: false)
                }
            }
            fixture = unitFixture
        }
        fixture.scrolled = scrolled
        fixture.scrollTargetID = scrollTargetID
        state.snapshotDetailFixture = fixture
    }

    /// A long folder name for the back pill: Chinese and Latin words, a resolution and a release tag.
    static var longFolderName: String { SampleText.pick("雾港的回声 Harbor Echo 4K 蓝光原盘 收藏版", latin: "Harbor Echo 4K Blu-ray Remux Collector Edition") }  // l10n-ignore

    // MARK: Surfaces

    static let drives: [FlayerRenderSurface] = [
        rootPage("drives-root", note: "The sources as a wall: three films of the library, one still, a drive nothing is known of, a share that is not mounted with two films, one media server."),
        rootPage("drives-root-two", note: "Two sources and nothing else.", prepare: { driveFixtureAccounts(pikPak: false, smb: false, servers: false) }),
        rootPage("drives-root-narrow-640", size: CGSize(width: 640, height: 720), note: "The same wall at 640 pt."),
        page("drives-root-online-notice", note: "Root page with the v2 online poster matching notice shown before acknowledgement.") { state in
            FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
            FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
            state.seedForSnapshot(selection: nil, driveRows: driveRows())
        },
        rootPage("drives-root-starting", note: "The wall while a QuarkFS prepare is in flight: a small spinner on its picture.", starting: ["quarkfs"]),
        rootPage("drives-root-quarkfs-not-running", note: "The wall with QuarkFS in need of attention: the sign on its picture and the message under its name.",
                 quark: { .needsAttention(RemoteDriveIssue(message: FL("QuarkFS \("1.1.2") 没有运行，请打开 QuarkFS 后重试。"), openApplicationBundleID: QuarkFSBridge.bundleID)) }),
        page("drives-root-empty", note: "Nothing added: the composed empty block with the two ways to add a source.", accounts: false) { state in
            state.seedForSnapshot(selection: nil)
        },
        quarkPage("legacy-available", note: "QuarkFS 1.1.2 legacy unauthenticated state with fixture files and the 23018 limitation note shown.", issue: { nil }, listing: true, quarkFSVersion: "1.1.2"),
        quarkPage("not-running", note: "QuarkFS installed (1.1.2) but not running: open-app and retry actions, no 23018 footnote.",
                  issue: { RemoteDriveIssue(message: FL("QuarkFS \("1.1.2") 没有运行，请打开 QuarkFS 后重试。"), openApplicationBundleID: QuarkFSBridge.bundleID) }),
        quarkPage("webdav-stopped", note: "QuarkFS running (1.1.2) with its local WebDAV service off: open-app and retry actions.",
                  issue: { RemoteDriveIssue(message: FL("QuarkFS \("1.1.2") 正在运行，但本机 WebDAV 服务未开启。请打开 QuarkFS 并启动连接后重试。"), openApplicationBundleID: QuarkFSBridge.bundleID) }),
        quarkPage("port-taken", note: "QuarkFS port held by another process: open-app and retry actions.",
                  issue: { RemoteDriveIssue(message: FL("本机端口 \(8686) 被已安装的 QuarkFS 应用之外的程序占用。请在 QuarkFS 中更换端口或关闭该程序后重试。"), openApplicationBundleID: QuarkFSBridge.bundleID) }),
        quarkPage("needs-setup", note: "QuarkFS 1.1.3 never opened / not initialized yet: open-app and retry actions.",
                  issue: { RemoteDriveIssue(message: FL("QuarkFS \("1.1.3") 尚未初始化本机 WebDAV 连接，请先打开 QuarkFS 并登录夸克账号后重试。"), openApplicationBundleID: QuarkFSBridge.bundleID) }),
        .init(name: "drives-quarkfs-not-installed", group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env) { state in
                let issue = RemoteDriveIssue(message: FL("没有安装 QuarkFS"))
                quarkState(state, availability: .needsAttention(issue), issue: issue)
            }
            built.notes.append("QuarkFS not-installed banner (retry only). In live use .notInstalled hides the row.")
            return built
        },
        page("drives-mounted-fuse-volume", note: "A user-mounted FUSE volume listed through the volume path, neutral fake paths.") { state in
            let fuse = URL(fileURLWithPath: "/home/example/Quark", isDirectory: true)
            state.seedForSnapshot(selection: .volume(fuse), path: [.init(title: "Quark", target: .folder(fuse))],
                                  files: driveFileEntries(under: fuse, [("Movies", .folder, nil), ("Horizon 4K.mkv", .media, 4_200_000_000),
                                                                        ("Horizon 4K.zh.srt", .subtitle, 54_000), ("Travel Clip.mp4", .media, 780_000_000)]),
                                  driveRows: driveRows(), volumes: [URL(fileURLWithPath: "/Volumes/Media", isDirectory: true), fuse])
        },
        page("drives-add-webdav", note: "The WebDAV form as a level of the page (breadcrumb root > form).") { $0.seedForSnapshot(selection: nil, driveRows: driveRows(), form: .webdav) },
        page("drives-add-server", note: "The Jellyfin / Emby form as a level of the page.") { $0.seedForSnapshot(selection: nil, driveRows: driveRows(), form: .server) },
        page("drives-add-share", note: "The SMB form as a level of the page.") { $0.seedForSnapshot(selection: nil, driveRows: driveRows(), form: .share) },
        page("drives-media-server", note: "Jellyfin: today's poster grid inside the new page.") { state in
            let items = serverItems([("Northern Lights", 2019, nil), ("The Long Harbor", 2021, nil), ("Paper Moons", 2016, nil), ("Quiet Valley", 2023, nil),
                                     ("Midnight Express", 2012, nil), ("Glass Garden", 2020, nil), ("Slow River", 2018, nil), ("Winter Light", 2022, nil)])
            let resume = serverItems([("Northern Lights", 2019, 2400), ("Quiet Valley", 2023, 900)])
            var posters: [String: NSImage] = [:]
            for (index, item) in (items + resume).enumerated() { posters[item.id] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 200, height: 300)) }
            let account = FlayerPreferencesStore.shared.value.mediaServers[0]
            state.seedForSnapshot(selection: .server(account.id), path: [.init(title: "Living room", target: .library(nil)), .init(title: "Movies", target: .library("movies"))],
                                  items: items, resume: resume, totalItems: 8, posters: posters, driveRows: driveRows())
        },
        page("drives-folder-loading", note: "The listing has run for more than 600 ms: eight skeleton tiles under the header.") {
            driveWebDAVFolder($0, files: [], phase: .skeleton, loading: true, footnote: nil)
        },
        page("drives-folder-slow", note: "The listing has run for more than 10 s: the slow notice with its cancel button above the skeleton.") {
            driveWebDAVFolder($0, files: [], phase: .slow, loading: true, footnote: nil)
        },
        page("drives-folder-empty", note: "An empty folder; the two subtitle files are hidden and the hint says so.") {
            driveWebDAVFolder($0, files: driveEntries([("Deep Sea S01E03.zh.srt", .subtitle, 62_000), ("Deep Sea S01E04.zh.srt", .subtitle, 64_000)]), footnote: nil)
        },
        page("drives-folder-filter-none", note: "A filter that matches nothing.") { driveWebDAVFolder($0, filter: "zzz") },
        page("drives-folder-disconnected", note: "A reload lost the connection: the last listing stays, dimmed, with the notice.") { driveWebDAVFolder($0, disconnected: true) },
        page("drives-folder-metered", note: "The metered-network notice.") {
            driveWebDAVFolder($0, status: DrivePictureSessionStatus(isMetered: true))
        },
        page("drives-folder-history-off", note: "The history-off notice; the list with the row of episode 4 hovered: its marking button is disabled.") { state in
            driveSeasonFolder(state, layout: .list, hover: 4, historyOn: false)
        },
        page("drives-folder-pictures-loading", note: "Pictures are being read: six tiles still loading (pulse frozen), the pinned footnote shows the reading figures.") {
            driveSeasonFolder($0, scenario: .picturesLoading, status: DrivePictureSessionStatus(driveReadsFinished: 4, driveReadsTotal: 12, bytesRead: 9_600_000),
                              footnote: nil)
        },
        page("drives-folder-grid", note: "A season folder as the grid: stills and frames, one episode in progress, two watched, accent dots on the unwatched, two loading tiles, a no-data tile, a generated tile, a folder tile.") {
            driveSeasonFolder($0)
        },
        page("drives-folder-online-notice", note: "Season folder with the v2 online poster matching notice at the top before acknowledgement.") { state in
            FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
            FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
            driveSeasonFolder(state, scenario: .generated)
        },
        .init(name: "drives-folder-online-notice-narrow-640", group: "drives", size: CGSize(width: 640, height: 400)) { env in
            var built = drivePageStage(env) { state in
                FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
                FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
                driveSeasonFolder(state, scenario: .generated)
            }
            built.notes.append("Season folder with the v2 online poster matching notice at 640 pt minimum width: chip buttons wrap cleanly under the text.")
            return built
        },
        page("drives-folder-list", note: "The same folder as the list; the row of episode 4 is hovered, so the marking button shows in its status column.") {
            driveSeasonFolder($0, layout: .list, hover: 4)
        },
        foldersPage("drives-folder-folders-grid", layout: .grid, note: "A folder of nothing but folders in the grid: pictures with the folder's sign, two blanks with their first letter, one watched."),
        foldersPage("drives-folder-folders-list", layout: .list, hover: 1, note: "The same folder as the list; the row of the second folder, which is sorted last, is under the pointer."),
        seasonsPage("drives-folder-seasons", layout: .grid, note: "The seasons of one series: the same picture, and on each the season it is, beside the folder's sign."),
        seasonsPage("drives-folder-seasons-list", layout: .list, note: "The same seasons as the list: the number and the sign share a small picture."),
        foldersPage("drives-folder-folders-grid-narrow-640", layout: .grid, size: CGSize(width: 640, height: 560), note: "The same grid at 640 pt."),
        foldersPage("drives-folder-folders-list-narrow-640", layout: .list, size: CGSize(width: 640, height: 560), hover: 1, note: "The same list at 640 pt, with the smaller pictures."),
        foldersPage("drives-folder-folders-largest-520", layout: .grid, size: CGSize(width: 520, height: 720), deep: true, textSize: .largest,
                    note: "The narrowest window with the largest text: the switch and the pictures keep their size, the path shortens."),
        foldersPage("drives-folder-deep-path-700", layout: .grid, size: CGSize(width: 700, height: 560), deep: true, note: "Six levels down at 700 pt: the hidden levels are in the menu of the path."),
        .init(name: "drives-folder-list-largest-520", group: "drives", size: CGSize(width: 520, height: 720)) { env in
            var built = drivePageStage(env) { state in
                FlayerPreferencesStore.shared.value.interfaceTextSize = .largest
                driveSeasonFolder(state, scenario: .noData, layout: .list)
            }
            built.notes.append("The list in the narrowest window with the largest text: the status stands first in the second line, also before the warning of a file without data.")
            return built
        },
        page("drives-folder-selection-list", note: "Three episodes selected in the list: outline and check on the small pictures, the band under the pointer only.") {
            driveSeasonFolder($0, layout: .list, hover: 5, selected: [2, 3, 4])
        },
        .init(name: "drives-folder-focus-grid", group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env, configureSession: { $0.ui.keyboardFocus.setKeyboardNavigating(true) }) { driveSeasonFolder($0, selected: [2], focused: 1) }
            built.notes.append("Episode 1 has the keyboard (the ring outside its picture), episode 2 beside it is selected (the outline on its picture).")
            return built
        },
        page("drives-folder-no-data", note: "The drive sent no data for two files: the generated tile with the no-data chip and the warning caption (grid).") {
            driveSeasonFolder($0, scenario: .noData)
        },
        page("drives-folder-no-data-list", note: "The same two files in the list: the warning line replaces the facts.") {
            driveSeasonFolder($0, scenario: .noData, layout: .list)
        },
        page("drives-folder-generated", note: "Frame reading is off for the drive: every tile is the generated picture.") {
            driveSeasonFolder($0, scenario: .generated)
        },
        page("drives-folder-read-failures", note: "Frame reading finished with 9 of 12 reads ending without a frame (5 timed out, 1 no data, 1 budget exhausted, 2 unavailable): tiles show per-reason chips and the persistent footnote agrees with every tile.") {
            driveSeasonFolder($0, scenario: .readFailures,
                              status: DrivePictureSessionStatus(driveReadsFinished: 12, driveReadsTotal: 12, bytesRead: 13_500_000,
                                                                readFailures: DrivePictureFailureCounts(timedOut: 5, noData: 1, budgetExhausted: 1, other: 2)))
        },
        page("drives-folder-bracketed", note: "Season folder with fully-bracketed episode names, no online titles, and frame reading off: parsed episode titles, aligned two-line rows, checksum exclusion, and centred film glyph on a tag-only file.") {
            driveBracketedFolder($0)
        },
        page("drives-folder-numbered", note: "Specials folder under a series with 01.mkv..04.mkv, a tag-only file showing the centred film glyph, and 2006.mkv staying a non-episode file.") {
            driveNumberedSpecialsFolder($0)
        },
        page("drives-folder-selection", note: "Three episodes selected: the outline on their pictures and the selection bar.") {
            driveSeasonFolder($0, selected: [2, 3, 4])
        },
        .init(name: "drives-folder-selection-narrow-640", group: "drives", size: CGSize(width: 640, height: 400)) { env in
            var built = drivePageStage(env) { driveSeasonFolder($0, selected: [2, 3, 4]) }
            built.notes.append("Three episodes selected at the 640 pt minimum width: the selection bar fits without overflowing (switching to compact when needed).")
            return built
        },
        .init(name: "drives-folder-error", group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env, configureSession: { session in
                session.model.phase = .failed(FlayerRenderFixture.driveFileMissingFailure)
                session.snapshotFailedOpenDriveName = "Home WebDAV"
            }) { driveSeasonFolder($0) }
            built.notes.append("A failed open from the drives folder page shows ErrorCard above the folder grid.")
            return built
        },
        page("drives-folder-long-names", note: "Long file names in the grid: the two-line title and the caption never touch.") {
            driveSeasonFolder($0, longNames: true)
        },
        page("drives-folder-long-names-list", note: "Long file names in the list: the name has one line and is cut at its end.") {
            driveSeasonFolder($0, longNames: true, layout: .list)
        },
        .init(name: "drives-folder-narrow-640", group: "drives", size: CGSize(width: 640, height: 400)) { env in
            drivePageStage(env) { driveSeasonFolder($0) }
        },
        .init(name: "drives-folder-narrow-640-list", group: "drives", size: CGSize(width: 640, height: 400)) { env in
            drivePageStage(env) { driveSeasonFolder($0, layout: .list, hover: 2) }
        },
        page("drives-folder-many", note: "2 400 clips in the grid, photographed in the middle of the scroll: only the visible rows are built (a lazy grid), the summary counts all of them.") {
            driveManyFolder($0)
        },
        page("drives-folder-many-list", note: "The same 2 400 clips as the list, scrolled to the middle.") { driveManyFolder($0, layout: .list) },
        .init(name: "drives-folder-contrast", group: "drives", usesWindowSize: true, forcesIncreaseContrast: true) { env in
            var built = drivePageStage(env) { driveSeasonFolder($0) }
            built.notes.append("The season grid with Increase Contrast: the generated tiles are darker (white text keeps 4.5:1), the secondary text takes its high-contrast colour.")
            return built
        },
        .init(name: "drives-folder-context-menu", group: "drives", size: CGSize(width: 1300, height: 480)) { env in
            var built = FlayerRenderBuilt(view: env.host(DriveMenuGallery(scene: .context).flayerTextScaleRoot()))
            built.notes.append("The context menus cannot be opened offscreen: this lists what they hold for a video that can resume, a watched video, a selection, a folder and a subtitle file, as wide as the longest item (the real menu is an NSMenu). Drawn from the same entries as the real menu.")
            return built
        },
        .init(name: "drives-folder-options-menu", group: "drives", size: CGSize(width: 1100, height: 420)) { env in
            var built = FlayerRenderBuilt(view: env.host(DriveMenuGallery(scene: .options).flayerTextScaleRoot()))
            built.notes.append("The options menu cannot be opened offscreen: this lists what it holds (with the sort submenu opened beside it), with every switch on and a failed picture, and with history off. Drawn from the same entries as the real menu.")
            return built
        },
        .init(name: "drives-overlay-folder", group: "drives", usesWindowSize: true, overVideo: true) { env in
            driveOverlayStage(env) { driveSeasonFolder($0, footnote: nil) }
        },
        .init(name: "drives-overlay-folder-online-notice", group: "drives", usesWindowSize: true, overVideo: true) { env in
            var built = driveOverlayStage(env) { state in
                FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
                FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
                driveSeasonFolder(state, scenario: .generated, footnote: nil)
            }
            built.notes.append("Overlay panel over video with the v2 online poster matching notice at the top.")
            return built
        },
        .init(name: "drives-overlay-root", group: "drives", usesWindowSize: true, overVideo: true) { env in
            driveOverlayStage(env) { state in
                let rows = driveRows()
                state.seedForSnapshot(selection: nil, driveRows: rows, sourceFilms: DriveArtFixture(env)?.sources(state, rows))
            }
        },
        page("drives-detail-series", note: "Detail page of episode 3 of a matched series: poster, eyebrow with the drive's name, facts, the three buttons, the episode list with names, listing facts and stills.") {
            driveDetail($0, scene: .series)
        },
        page("drives-detail-series-scrolled", note: "Series detail page scrolled to clicked episode 3: the selected row has a fill and a leading accent dot below the sticky bar.") {
            driveDetail($0, scene: .series, scrolled: true)
        },
        page("drives-detail-series-cast", note: "Series detail page scrolled to the cast and information sections below the episode list.") {
            driveDetail($0, scene: .series, scrolled: true, scrollTargetID: "detail-cast")
        },
        page("drives-detail-film", note: "Detail page of a matched drive film: poster, distinct overview and backdrop, cast row and files section.") {
            driveDetail($0, scene: .film)
        },
        page("drives-detail-film-info", note: "Matched drive film detail page scrolled to the information section so all metadata rows are visible.") {
            driveDetail($0, scene: .film, scrolled: true, scrollTargetID: "detail-info")
        },
        page("drives-detail-unmatched", note: "Detail page of a file the parser does not recognise: the generated poster, the frame as the card's ground, size, duration, resolution, track counts and the sidecar subtitle line.") {
            driveDetail($0, scene: .unmatched)
        },
        page("drives-detail-no-data", note: "The drive sent no data for the clicked file: the notice with Read again and Play anyway above the card; the primary button stays on.") {
            driveDetail($0, scene: .noData)
        },
        page("drives-detail-online-notice", note: "Detail page with the v2 online poster matching notice shown above the card before acknowledgement.") { state in
            FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
            FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
            driveDetail(state, scene: .unmatched)
        },
        page("drives-detail-history-off", note: "History off: the third button is disabled and the overview area says the history is off.") {
            driveDetail($0, scene: .historyOff)
        },
        .init(name: "drives-detail-error", group: "drives", usesWindowSize: true) { env in
            var built = drivePageStage(env, configureSession: { session in
                session.model.phase = .failed(FlayerRenderFixture.driveFileMissingFailure)
                session.snapshotFailedOpenDriveName = "Home WebDAV"
            }) { driveDetail($0, scene: .series) }
            built.notes.append("A failed open from the drive detail page shows ErrorCard above the header card.")
            return built
        },
        .init(name: "drives-detail-narrow-640", group: "drives", size: CGSize(width: 640, height: 720)) { env in
            drivePageStage(env) { driveDetail($0, scene: .series) }
        },
        .init(name: "drives-overlay-detail-scrolled", group: "drives", usesWindowSize: true, overVideo: true) { env in
            var built = driveOverlayStage(env) { driveDetail($0, scene: .series, scrolled: true) }
            built.notes.append("Pinned episode heading over the moving stills, on the same ground as the scrolled toolbar.")
            return built
        },
        .init(name: "drives-overlay-detail-cast", group: "drives", usesWindowSize: true, overVideo: true) { env in
            var built = driveOverlayStage(env) { driveDetail($0, scene: .series, scrolled: true, scrollTargetID: "detail-cast") }
            built.notes.append("Drive overlay scrolled to the real cast row. Use the largest text size to inspect its leading edge.")
            return built
        },
        .init(name: "drives-folder-long-parent", group: "drives", size: CGSize(width: 760, height: 600)) { env in
            drivePageStage(env) { state in
                driveSeasonFolder(state)
                let parent = state.path.count - 2
                let previous = state.path[parent]
                state.path[parent] = NASBrowserState.Crumb(title: String(repeating: longFolderName + " · ", count: 3) + "4K",
                                                          target: previous.target)
            }
        },
        .init(name: "drives-overlay-detail", group: "drives", usesWindowSize: true, overVideo: true) { env in
            driveOverlayStage(env) { driveDetail($0, scene: .series) }
        },
        .init(name: "drives-overlay-detail-long", group: "drives", usesWindowSize: true, overVideo: true) { env in
            var built = driveOverlayStage(env) { driveDetail($0, scene: .series, longFolder: true) }
            built.notes.append("The overlay bar's back pill with a long folder name: it is offered at most 40% of the bar and keeps its leading position. At this width the whole name fits inside that share, so it is not cut here; the tooltip and the spoken label carry the full name in any case.")
            return built
        },
        .init(name: "detail-back-long-760", group: "drives", size: CGSize(width: 760, height: 600)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, longFolder: true) }
            built.notes.append("760 pt is below the sidebar breakpoint, so the compact top row is drawn (search icon, 首页 / 最近播放 switch, four open actions); the pill is capped against the search field's least width and the long name fits.")  // l10n-ignore
            return built
        },
        .init(name: "detail-back-long-640", group: "drives", size: CGSize(width: 640, height: 600)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, longFolder: true) }
            built.notes.append("640 pt, compact top row: the long name no longer fits, so the pill is cut in the middle (the start and the end of the name stay) and keeps its single line; the search field is already the icon button.")
            return built
        },
        .init(name: "detail-back-long-de-760", group: "drives", size: CGSize(width: 760, height: 600), language: .de) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, longFolder: true) }
            built.notes.append("The compact row at 760 pt in German (the switch and the page labels are longer). Rendered in German whatever the run's language.")
            return built
        },
        .init(name: "detail-back-long-scrolled", group: "drives", size: CGSize(width: 760, height: 600)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, scrolled: true, longFolder: true) }
            built.notes.append("760 pt, compact row, scrolled: the compact play button and the page pop-up join the row, so the row is full and the pill is cut in the middle by the row's room, below its own cap.")
            return built
        },
        .init(name: "detail-back-long-wide-1180", group: "drives", size: CGSize(width: 1180, height: 600)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, longFolder: true) }
            built.notes.append("1180 pt: the sidebar is shown, so the wide top row is drawn with the search field centred at its full width; the pill takes the room left of the field and is cut in the middle.")
            return built
        },
        .init(name: "detail-back-long-wide-edge", group: "drives", size: CGSize(width: FlayerMetrics.homeSidebarWidth + FlayerMetrics.homeContentBreakpoint, height: 600)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, longFolder: true) }
            built.notes.append("The narrowest window that still shows the sidebar: the wide row at its least room, the pill is cut to what the centred field leaves.")
            return built
        },
        .init(name: "detail-back-long-wide-scrolled", group: "drives", size: CGSize(width: 1180, height: 600)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .series, scrolled: true, longFolder: true) }
            built.notes.append("1180 pt, wide row, scrolled: the search field gives way to its icon, the sticky title follows the pill and the play button sits at the trailing end; the pill takes at most 40% of the row.")
            return built
        },
        .init(name: "detail-drive-series-units", group: "drives", size: CGSize(width: 1180, height: 980)) { env in
            var built = drivePageStage(env) { driveDetail($0, scene: .seriesUnits) }
            built.notes.append("Drive series page with one discovered related-series group (Chrono Gate 0) and one film unit (Echo of Fog Harbor) in the group picker, rendered on the drive detail screen.")
            return built
        },
    ]
}

// MARK: - The menus as pictures

/// The browser's two menus as stand-ins (a real menu cannot be photographed offscreen), drawn from the entries the real ones are built from.
@MainActor
private struct DriveMenuGallery: View {
    enum Scene { case context, options }
    let scene: Scene

    private struct Case: Identifiable {
        let name: String
        let entries: [DriveMenuEntry]
        var id: String { name }
    }

    private var cases: [Case] {
        switch scene {
        case .context:
            return [
                Case(name: "Video that can resume", entries: DriveMenus.context(kind: .video, isInSelection: false, selectionCount: 0, isResumable: true, hasDetail: true, isWatched: false, historyOn: true)),
                Case(name: "Watched video, history off", entries: DriveMenus.context(kind: .video, isInSelection: false, selectionCount: 0, isResumable: false, hasDetail: true, isWatched: true, historyOn: false)),
                Case(name: "Three selected", entries: DriveMenus.context(kind: .video, isInSelection: true, selectionCount: 3, isResumable: false, hasDetail: true, isWatched: false, historyOn: true)),
                Case(name: "Folder", entries: DriveMenus.context(kind: .folder, isInSelection: false, selectionCount: 0, isResumable: false, hasDetail: false, isWatched: false, historyOn: true)),
                Case(name: "Subtitle file", entries: DriveMenus.context(kind: .subtitle, isInSelection: false, selectionCount: 0, isResumable: false, hasDetail: false, isWatched: false, historyOn: true)),
            ]
        case .options:
            let on = DriveMenus.options(showsListingControls: true, sort: DriveBrowserSort(field: .modified, ascending: false), showsSubtitles: true, frameReadingDrive: true,
                                        hasFailedPictures: true, historyOn: true)
            var sort: [DriveMenuEntry] = []
            if case .submenu(let children) = on[0].role { sort = children }
            return [
                Case(name: "Options, all switches on", entries: on),
                Case(name: "Sort submenu", entries: sort),
                Case(name: "Share, history off", entries: DriveMenus.options(showsListingControls: true, sort: DriveBrowserSort(), showsSubtitles: false, frameReadingDrive: nil, hasFailedPictures: false, historyOn: false)),
            ]
        }
    }

    private func width(_ entries: [DriveMenuEntry]) -> CGFloat {
        let font = FlayerFit.nsFont(.rowLabel)
        let widest = entries.map { FlayerFit.textWidth($0.title, font: font) }.max() ?? 0
        // Row padding, the check column, its gap, the submenu arrow and the menu's own inset.
        return max(150, ceil(widest) + FlayerSpace.sm * 2 + FlayerSpace.lg + FlayerSpace.sm * 2 + 16 + FlayerSpace.xs * 2 + 8)
    }

    var body: some View {
        FlayerFlowLayout(spacing: FlayerSpace.xl) {
            ForEach(cases) { item in
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    Text(item.name).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(item.entries) { entry in row(entry) }
                    }
                    .padding(FlayerSpace.xs)
                    .frame(width: width(item.entries), alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.raised))
                    .overlay(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.hairline))
                    .flayerShadow(.popover)
                }
                .frame(width: width(item.entries), alignment: .topLeading)
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }

    @ViewBuilder private func row(_ entry: DriveMenuEntry) -> some View {
        switch entry.role {
        case .divider:
            Rectangle().fill(FlayerPalette.hairline).frame(height: 1).padding(.vertical, FlayerSpace.xs)
        default:
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: "checkmark").font(.flayerGlyph(11, weight: .semibold)).frame(width: FlayerSpace.lg)
                    .opacity(isChecked(entry) ? 1 : 0).accessibilityHidden(true)
                Text(entry.title).flayerFont(.rowLabel).lineLimit(1)
                Spacer(minLength: FlayerSpace.sm)
                if case .submenu = entry.role { Image(systemName: "chevron.right").font(.flayerGlyph(11, weight: .semibold)).accessibilityHidden(true) }
            }
            .foregroundStyle(entry.isEnabled ? FlayerPalette.textPrimary : FlayerPalette.textTertiary)
            .padding(.horizontal, FlayerSpace.sm).frame(height: FlayerMetrics.sidebarRowHeight - FlayerSpace.sm)
        }
    }

    private func isChecked(_ entry: DriveMenuEntry) -> Bool {
        if case .checked(let on) = entry.role { return on }
        return false
    }
}
