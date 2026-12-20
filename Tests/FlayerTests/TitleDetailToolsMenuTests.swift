import Foundation
import Testing
@testable import Flayer

@Suite("Title detail tools menu")
@MainActor
struct TitleDetailToolsMenuTests {
    private func local(_ name: String) -> URL { URL(fileURLWithPath: "/fixture/Shows/星环战记/\(name)") } // l10n-ignore
    private func remote(_ name: String) -> URL { URL(string: "https://dav.example.com/dav/星环战记/\(name)")! } // l10n-ignore

    private func file(_ id: Int64, season: Int = 1, chapters: Int?, url: URL? = nil) -> TitleDetailFile {
        TitleDetailFile(id: id, url: url ?? local("E\(id).mkv"), title: "E\(id)", season: season, episode: Int(id),
                        technical: .init(container: "mkv", chapterCount: chapters))
    }

    private func facts(_ files: [TitleDetailFile], offline: Bool = false, patterns: Bool = true, series: Bool = true, drive: Bool = false) -> TitleDetailToolsMenu.Facts {
        .init(offlineOffered: offline, patternsOn: patterns, isSeries: series, isDrive: drive, groupFiles: files)
    }

    private func three(_ chapters: Int? = 0) -> [TitleDetailFile] { (1...3).map { file(Int64($0), chapters: chapters) } }

    // MARK: Which items exist

    @Test func theTwoItemsAppearOnTheirOwnConditionsAndInOrder() {
        #expect(TitleDetailToolsMenu.items(facts: facts(three(), offline: true)) == [.offlinePrefetch, .episodePatterns])
        #expect(TitleDetailToolsMenu.items(facts: facts(three(), offline: false)) == [.episodePatterns])
        #expect(TitleDetailToolsMenu.items(facts: facts([], offline: true)) == [.offlinePrefetch])
        #expect(TitleDetailToolsMenu.Item.offlinePrefetch.title == FL("离线预取…"))
        #expect(TitleDetailToolsMenu.Item.episodePatterns.title == FL("检测片头片尾…"))
    }

    @Test func noItemMeansNoButton() {
        #expect(TitleDetailToolsMenu.items(facts: .init()).isEmpty)
        #expect(TitleDetailToolsMenu.items(facts: facts(three(), patterns: false)).isEmpty, "the switch is off")
        #expect(TitleDetailToolsMenu.items(facts: facts(three(), series: false)).isEmpty, "a film has no patterns window")
    }

    @Test func theDetectionItemNeedsAtLeastThreeEpisodes() {
        #expect(TitleDetailToolsMenu.items(facts: facts(Array(three().prefix(2)))).isEmpty)
        #expect(TitleDetailToolsMenu.items(facts: facts(three())) == [.episodePatterns])
        #expect(TitleDetailToolsMenu.items(facts: facts((1...4).map { file(Int64($0), chapters: 0) })) == [.episodePatterns])
    }

    @Test func aDrivePageOffersOnlyThePrefetch() {
        #expect(TitleDetailToolsMenu.items(facts: facts(three(), offline: true, drive: true)) == [.offlinePrefetch])
        #expect(TitleDetailToolsMenu.items(facts: facts(three(), offline: false, drive: true)).isEmpty)
    }

    // MARK: Chapter counts (back-end item R7)

    @Test func threeEpisodesKnownToHaveNoChaptersCount() {
        #expect(TitleDetailToolsMenu.knownNoChapterCount(in: three(0)) == 3)
        #expect(TitleDetailToolsMenu.items(facts: facts(three(0))) == [.episodePatterns])
    }

    @Test func unknownChapterCountsNeverCountAsNone() {
        #expect(TitleDetailToolsMenu.knownNoChapterCount(in: three(nil)) == 0)
        #expect(TitleDetailToolsMenu.items(facts: facts(three(nil))).isEmpty, "files never played or probed stay out until their count is known")
        let mixed = [file(1, chapters: 0), file(2, chapters: 0), file(3, chapters: nil)]
        #expect(TitleDetailToolsMenu.items(facts: facts(mixed)).isEmpty, "two zeros and one unknown are two")
    }

    @Test func fileWithChaptersDoNotCount() {
        let files = [file(1, chapters: 0), file(2, chapters: 0), file(3, chapters: 7), file(4, chapters: 1)]
        #expect(TitleDetailToolsMenu.knownNoChapterCount(in: files) == 2)
        #expect(TitleDetailToolsMenu.items(facts: facts(files)).isEmpty)
        #expect(TitleDetailToolsMenu.items(facts: facts(files + [file(5, chapters: 0)])) == [.episodePatterns])
    }

    @Test func oneFileInTwoRowsCountsOnce() {
        let same = local("E1.mkv")
        let files = [file(1, chapters: 0, url: same), file(2, chapters: 0, url: same), file(3, chapters: 0)]
        #expect(TitleDetailToolsMenu.knownNoChapterCount(in: files) == 2)
        #expect(TitleDetailToolsMenu.items(facts: facts(files)).isEmpty)
        let spelled = [file(1, chapters: 0, url: URL(fileURLWithPath: "/fixture/Shows/./E1.mkv")), file(2, chapters: 0, url: URL(fileURLWithPath: "/fixture/Shows/E1.mkv")),
                       file(3, chapters: 0, url: URL(fileURLWithPath: "/fixture/Shows/E3.mkv"))]
        #expect(TitleDetailToolsMenu.knownNoChapterCount(in: spelled) == 2, "the same path spelled two ways is one file")
    }

    @Test func filesThatAreNotOnThisMacDoNotCount() {
        let files = [file(1, chapters: 0), file(2, chapters: 0), file(3, chapters: 0, url: remote("E3.mkv"))]
        #expect(TitleDetailToolsMenu.knownNoChapterCount(in: files) == 2)
        #expect(TitleDetailToolsMenu.items(facts: facts(files)).isEmpty)
    }

    // MARK: The group the count reads

    @Test func onlyTheSelectedGroupCounts() {
        let files = (1...3).map { file(Int64($0), season: 1, chapters: 0) } + [file(11, season: 2, chapters: 0), file(12, season: 2, chapters: 0)]
        let page = TitleDetailLocal(titleKey: "k", displayTitle: "星环战记", kind: .series, files: files, preferredFileID: 1) // l10n-ignore
        #expect(TitleDetailToolsMenu.groupFiles(of: page, selected: .numbered(1)).count == 3)
        #expect(TitleDetailToolsMenu.groupFiles(of: page, selected: .numbered(2)).count == 2)
        #expect(TitleDetailToolsMenu.groupFiles(of: page, selected: .films).isEmpty)
        #expect(TitleDetailToolsMenu.groupFiles(of: page, selected: .numbered(9)).isEmpty)
        #expect(TitleDetailToolsMenu.groupFiles(of: page, selected: nil).count == 5)
    }

    // MARK: Reading the preferences

    private func preferences(vod: Bool = true, patterns: Bool = true, offline: Bool = true) -> FlayerPreferences {
        var prefs = FlayerPreferences()
        prefs.vodEnabled = vod; prefs.episodePatternsEnabled = patterns; prefs.offlinePrefetchEnabled = offline
        prefs.webDAVServers = [FlayerWebDAVServer(name: "Home WebDAV", baseURL: URL(string: "https://dav.example.com/dav")!, userName: "fixture")]
        return prefs
    }

    private func page(_ files: [TitleDetailFile], kind: TitleDetailKind = .series) -> TitleDetailLocal {
        TitleDetailLocal(titleKey: "k", displayTitle: "星环战记", kind: kind, files: files, preferredFileID: files.first?.id) // l10n-ignore
    }

    @Test func theFactsFollowTheSwitchesAndTheEpisodeAddress() {
        let files = three(0)
        let both = TitleDetailToolsMenu.facts(preferences: preferences(), local: page(files), selected: .numbered(1), isDrive: false, episodeURL: remote("E1.mkv"))
        #expect(TitleDetailToolsMenu.items(facts: both) == [.offlinePrefetch, .episodePatterns])
        let localEpisode = TitleDetailToolsMenu.facts(preferences: preferences(), local: page(files), selected: .numbered(1), isDrive: false, episodeURL: local("E1.mkv"))
        #expect(TitleDetailToolsMenu.items(facts: localEpisode) == [.episodePatterns], "a file on this Mac is in no WebDAV server")
        let masterOff = TitleDetailToolsMenu.facts(preferences: preferences(vod: false), local: page(files), selected: .numbered(1), isDrive: false, episodeURL: remote("E1.mkv"))
        #expect(TitleDetailToolsMenu.items(facts: masterOff).isEmpty, "the master switch closes both")
        let shipped = TitleDetailToolsMenu.facts(preferences: FlayerPreferences(), local: page(files), selected: .numbered(1), isDrive: false, episodeURL: remote("E1.mkv"))
        #expect(TitleDetailToolsMenu.items(facts: shipped).isEmpty, "a build ships with everything off")
        let ownOff = TitleDetailToolsMenu.facts(preferences: preferences(patterns: false, offline: false), local: page(files), selected: .numbered(1), isDrive: false, episodeURL: remote("E1.mkv"))
        #expect(TitleDetailToolsMenu.items(facts: ownOff).isEmpty)
    }

    @Test func aFilmPageHasNoPrefetchNorDetection() {
        let film = TitleDetailToolsMenu.facts(preferences: preferences(), local: page(three(0), kind: .film), selected: nil, isDrive: false, episodeURL: remote("E1.mkv"))
        #expect(TitleDetailToolsMenu.items(facts: film).isEmpty)
    }

    // MARK: Playing a stored copy (7.2)

    @Test func aCopyIsAskedForOnlyOnAWebDAVAddressWithTheSwitchOn() {
        #expect(TitleDetailOfflinePlay.mayHaveCopy(of: remote("E1.mkv"), preferences: preferences()))
        #expect(!TitleDetailOfflinePlay.mayHaveCopy(of: local("E1.mkv"), preferences: preferences()))
        #expect(!TitleDetailOfflinePlay.mayHaveCopy(of: remote("E1.mkv"), preferences: preferences(offline: false)))
        #expect(!TitleDetailOfflinePlay.mayHaveCopy(of: remote("E1.mkv"), preferences: preferences(vod: false)))
        #expect(!TitleDetailOfflinePlay.mayHaveCopy(of: URL(string: "https://other.example.com/E1.mkv")!, preferences: preferences()))
    }

    @Test func anEpisodeRowChecksTheSelectedCopyForBothResumeAndPlayFromStart() throws {
        let row = TitleDetailFile(id: 2, url: remote("E2.mkv"), title: "E2", season: 1, episode: 2,
                                  duration: 1_800, resumePosition: 320)
        let detail = page([file(1, chapters: nil, url: remote("E1.mkv")), row])
        let selected = try #require(detail.file(forID: row.id))
        for fromStart in [false, true] {
            let request = fromStart ? selected.playFromStartRequest : selected.continueRequest
            guard case .url(let url) = request.source else { Issue.record("Expected an episode address"); return }
            #expect(url == row.url && request.startTime == (fromStart ? 0 : 320))
            #expect(TitleDetailOfflinePlay.mayHaveCopy(of: url, preferences: preferences()))
            #expect(TitleDetailOfflinePlay.mediaID(of: url, in: detail) == row.id)
            #expect(!TitleDetailOfflinePlay.mayHaveCopy(of: url, preferences: preferences(offline: false)))
        }
    }

    @Test func theLibraryRowOfAnAddressIsFoundAmongTheFilesAndTheirAlternateCopies() {
        let alternate = TitleDetailFile.AlternateSource(id: 77, url: remote("E2.mkv"), title: "E2")
        let files = [file(1, chapters: nil, url: remote("E1.mkv")),
                     TitleDetailFile(id: 2, url: local("E2.mkv"), title: "E2", season: 1, episode: 2, alternateSources: [alternate]),
                     file(-5, chapters: nil, url: remote("E5.mkv"))]
        let page = page(files)
        #expect(TitleDetailOfflinePlay.mediaID(of: remote("E1.mkv"), in: page) == 1)
        #expect(TitleDetailOfflinePlay.mediaID(of: remote("E2.mkv"), in: page) == 77)
        #expect(TitleDetailOfflinePlay.mediaID(of: remote("E5.mkv"), in: page) == nil, "a file without a library row has no copy")
        #expect(TitleDetailOfflinePlay.mediaID(of: remote("E9.mkv"), in: page) == nil)
    }
}

// MARK: - The model layer: chapter counts of discovered drive files survive a refresh

@Suite("Title detail model chapter counts")
@MainActor
struct TitleDetailModelChapterCountTests {
    private static let base = URL(string: "https://nas.example.invalid/")!

    private func entry(_ folders: [String], _ name: String) -> NetworkShareEntry {
        var url = Self.base
        for folder in folders { url = url.appendingPathComponent(folder, isDirectory: true) }
        return NetworkShareEntry(url: url.appendingPathComponent(name), name: name, kind: .media, size: 1_000_000, modified: nil)
    }

    @Test func aRefreshKeepsKnownCountsAndNeverTurnsUnknownIntoZero() async throws {
        let folders = ["动漫", "（2009）晴空物语", "第一季"] // l10n-ignore
        let names = (1...3).map { String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", $0) }
        let entries = names.map { entry(folders, $0) }
        let output = try #require(DriveTitleDetailSource.make(.init(
            driveName: "NAS", folderNames: folders, entries: entries, clicked: entries[0],
            stableURL: { $0.kind == .media ? $0.url : nil }, watch: { _ in nil })))

        // A unit folder next to the season, four files of it: the state read for each decides what the page keeps.
        let unitFolder = Self.base.appendingPathComponent("动漫/（2009）晴空物语/第二季/", isDirectory: true) // l10n-ignore
        let prior: [Int?] = [nil, nil, 0, nil]
        let unitFiles = prior.enumerated().map { index, chapters in
            TitleDetailFile(id: -Int64(index + 1), url: unitFolder.appendingPathComponent("u\(index + 1).mkv"), title: "u\(index + 1)", season: 2, episode: index + 1,
                            technical: .init(container: "mkv", chapterCount: chapters))
        }
        let unit = TitleDetailDiscoveredUnit(key: "第二季", folderName: "第二季", folderURL: unitFolder, isWeakUnit: false, compositeTitle: "晴空物语 第二季", // l10n-ignore
                                             compositeKey: "unit-key", anchorTitle: "晴空物语", anchorYear: 2009, files: unitFiles, classification: .episodeLike) // l10n-ignore
        var result = DriveDetailUnitDiscoveryResult(units: [unit])
        var paths: [Int64: String] = [:]
        for file in unitFiles {
            let source = MediaSource(url: file.url, kind: .url)
            result.stableSourcesByID[file.id] = source
            paths[file.id] = MediaLibrary.playbackPath(for: source)
        }
        let states: [String: DriveWatchState] = [
            paths[-1]!: DriveWatchState(position: 10, chapterCount: 0),   // known 0 arrives
            paths[-2]!: DriveWatchState(position: 10, chapterCount: 5),   // a positive count arrives
            paths[-3]!: DriveWatchState(position: 10, chapterCount: nil), // nothing new: the known 0 stays
            paths[-4]!: DriveWatchState(position: 10, chapterCount: nil), // unknown stays unknown
        ]
        let binding = DriveDetailBinding(output: output, historyOn: { true }, readWatchStates: { _ in states }, discoverUnits: { result })
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let task = model.driveUnitDiscoveryTask { await task.value }
        binding.notifyWatchStatesChanged()
        await model.driveWatchRefreshTask?.value

        let refreshed = try #require(model.local.discoveredUnits.first).files.sorted { $0.id > $1.id }
        #expect(refreshed.map(\.id) == [-1, -2, -3, -4])
        #expect(refreshed.map { $0.technical.chapterCount } == [0, 5, 0, nil])
    }
}
