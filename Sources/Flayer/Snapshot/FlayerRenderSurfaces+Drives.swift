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
                ? String(format: "The Descent Below The Last Charted Light Extended Cut With Commentary Reel %02d.2160p.WEB-DL.DDP5.1.HEVC-GROUP.mkv", number)
                : String(format: "Deep Sea S01E%02d.mp4", number)
            entries.append(NetworkShareEntry(url: seasonEpisodeURL(number, name: name), name: name, kind: .media, size: Int64(380_000_000 + number * 9_000_000),
                                             modified: Date(timeIntervalSince1970: 1_700_000_000 + Double(number) * 86_400)))
        }
        return entries
    }

    /// Seeds a browser state with the season folder of Home WebDAV (Deep Sea, S01): 12 episodes and one folder.
    static func driveSeasonFolder(_ state: NASBrowserState, scenario: DriveSeasonScenario = .mixed, longNames: Bool = false, layout: DriveBrowserLayout = .grid,
                                  hover: Int? = nil, selected: [Int] = [], status: DrivePictureSessionStatus = DrivePictureSessionStatus(),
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
    static func driveDetail(_ state: NASBrowserState, scene: DriveDetailScene, scrolled: Bool = false, scrollTargetID: String? = nil) {
        switch scene {
        case .series, .noData, .historyOff:
            driveSeasonFolder(state, historyOn: scene != .historyOff)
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
        case .film, .unmatched: clicked = state.files[0]
        case .series, .noData, .historyOff: clicked = state.files[3]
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
        }
        fixture.scrolled = scrolled
        fixture.scrollTargetID = scrollTargetID
        state.snapshotDetailFixture = fixture
    }

    // MARK: Surfaces

    static let drives: [FlayerRenderSurface] = [
        page("drives-root", note: "Root page: the QuarkFS card ready, Home WebDAV, PikPak, one SMB share, one media server.") { state in
            state.seedForSnapshot(selection: nil, driveRows: driveRows())
        },
        page("drives-root-online-notice", note: "Root page with the v2 online poster matching notice shown before acknowledgement.") { state in
            FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
            FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
            state.seedForSnapshot(selection: nil, driveRows: driveRows())
        },
        page("drives-root-starting", note: "Root page while a QuarkFS prepare is in flight (starting label with mini progress indicator).") { state in
            state.seedForSnapshot(selection: nil, driveRows: driveRows(), startingDrives: ["quarkfs"])
        },
        page("drives-root-quarkfs-not-running", note: "Root page with the QuarkFS card in the warning state.") { state in
            let issue = RemoteDriveIssue(message: FL("QuarkFS \("1.1.2") 没有运行，请打开 QuarkFS 后重试。"), openApplicationBundleID: QuarkFSBridge.bundleID)
            state.seedForSnapshot(selection: nil, driveRows: driveRows(quark: .needsAttention(issue)))
        },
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
        page("drives-folder-selection", note: "Three episodes selected: the outline on their pictures, the selected fill and the selection bar.") {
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
        page("drives-folder-long-names-list", note: "Long file names in the list: the file name is cut in the middle.") {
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
            driveOverlayStage(env) { $0.seedForSnapshot(selection: nil, driveRows: driveRows()) }
        },
        page("drives-detail-series", note: "Detail page of episode 3 of a matched series: poster, eyebrow with the drive's name, facts, the three buttons, the episode list with names, listing facts and stills.") {
            driveDetail($0, scene: .series)
        },
        page("drives-detail-series-scrolled", note: "Series detail page scrolled to clicked episode 3: shows the accent outline on the clicked row and the sticky top bar.") {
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
        .init(name: "drives-overlay-detail", group: "drives", usesWindowSize: true, overVideo: true) { env in
            driveOverlayStage(env) { driveDetail($0, scene: .series) }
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
