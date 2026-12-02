import Foundation
import Testing
@testable import Flayer

private let detailBase = "https://drive.example/dav/Deep%20Sea/S01/"

private func detailEntry(_ name: String, _ kind: NetworkShareEntry.Kind = .media, size: Int64? = 400_000_000) -> NetworkShareEntry {
    NetworkShareEntry(url: URL(string: detailBase + name.replacingOccurrences(of: " ", with: "%20"))!, name: name, kind: kind, size: size, modified: nil)
}

private func detailInput(_ entries: [NetworkShareEntry], clicked: Int, watch: [URL: DriveWatchState] = [:], folders: [String] = ["Deep Sea", "S01"]) -> DriveTitleDetailSource.Input {
    DriveTitleDetailSource.Input(driveName: "Home WebDAV", folderNames: folders, entries: entries, clicked: entries[clicked],
                                 stableURL: { $0.kind == .media ? $0.url : nil }, watch: { watch[$0.id] })
}

@Suite struct DriveTitleDetailSourceTests {
    private let series = [detailEntry("Extras", .folder, size: nil), detailEntry("Deep Sea S01E02.mp4"), detailEntry("Deep Sea S01E01.mp4"), detailEntry("Deep Sea S01E03.mp4"),
                          detailEntry("Deep Sea S01E03.zh.srt", .subtitle, size: 60_000), detailEntry("Deep Sea S01E03.en.srt", .subtitle, size: 60_000)]

    @Test func twoNumberedVideosMakeASeriesPinnedOnTheClickedFile() throws {
        let output = try #require(DriveTitleDetailSource.make(detailInput(series, clicked: 3)))
        let local = output.local
        #expect(local.kind == .series && local.isDrive && local.displayTitle == "Deep Sea")
        #expect(local.files.count == 3, "videos only: no folder, no subtitle file")
        #expect(local.seasons.count == 1 && local.seasons[0].episodes.map(\.episode) == [1, 2, 3], "episodes in order whatever the listing order")
        #expect(local.playbackFile?.id == local.pinnedFileID && local.playbackFile?.episode == 3, "the clicked file, not the next unwatched one")
        #expect(local.playbackFile?.title == "Deep Sea S01E03.mp4")
        #expect(output.query?.kind == .series && output.query?.title == "Deep Sea" && output.season == 1)
        #expect(output.sidecars == ["Deep Sea S01E03.zh.srt", "Deep Sea S01E03.en.srt"])
    }

    @Test func pinnedFileDecidesThePrimaryButton() throws {
        let clicked = series[3]
        let watch = [clicked.url: DriveWatchState(position: 600, duration: 1_440)]
        let output = try #require(DriveTitleDetailSource.make(detailInput(series, clicked: 3, watch: watch)))
        let primary = TitleDetailCard.drivePrimary(local: output.local)
        #expect(primary.showsFromStart && primary.isEnabled && !primary.fileIsMissing)
        #expect(primary.title.contains(FL("第 \(3) 集")))
        let fresh = try #require(DriveTitleDetailSource.make(detailInput(series, clicked: 1)))
        #expect(!TitleDetailCard.drivePrimary(local: fresh.local).showsFromStart)
    }

    @Test func aSingleUnnumberedFileIsNotASeriesAndHasNoLookup() throws {
        let entries = [detailEntry("a1b2c3d4e5f6.mp4")]
        let output = try #require(DriveTitleDetailSource.make(detailInput(entries, clicked: 0, folders: ["Misc"])))
        #expect(output.local.kind == .other && output.query == nil)
        #expect(output.local.titleKey.hasPrefix("drive:"), "never a library title key")
        #expect(output.local.files.count == 1 && output.local.files[0].title == "a1b2c3d4e5f6.mp4")
    }

    @Test func aFilmFileIsAFilmWithAYearAndAFilmQuery() throws {
        let entries = [detailEntry("Platform Seven (2020).mkv"), detailEntry("Other Film (2018).mkv")]
        let output = try #require(DriveTitleDetailSource.make(detailInput(entries, clicked: 0, folders: ["Films"])))
        #expect(output.local.kind == .film && output.local.year == 2020)
        let expected = MediaTitleParser.parse(name: "Platform Seven (2020).mkv", isFolder: false, parents: ["Films"])
        #expect(output.query == DriveLookupQuery(parsed: expected, kind: .film))
    }

    @MainActor @Test func personalNumberedFilesInBareSeasonFolderMakeNoLookupQuery() async throws {
        let entries = [detailEntry("第01集 小明的生日.mp4"), detailEntry("第02集 公园散步.mp4")]
        let output = try #require(DriveTitleDetailSource.make(detailInput(entries, clicked: 0, folders: ["Season 1"])))
        #expect(output.local.kind == .series)
        #expect(output.query == nil, "raw episode file name must never become an online lookup query")
        let lookup = FakeDriveOnlineLookup()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DrivePrivacy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let state = NASBrowserState(environment: env, services: .fakes(lookup: lookup))
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"),
                              path: [.init(title: "Home", target: .remote(root)),
                                     .init(title: "Season 1", target: .remote(RemoteDriveFolder(url: URL(string: detailBase)!)))],
                              files: entries)
        state.showDetail(entries[0])
        let binding = try #require(state.detail?.binding)
        #expect(!binding.canLookUp)
        let result = await binding.lookup()
        #expect(result.enrichment == nil && lookup.sentQueries.isEmpty)
    }

    @Test func foldersSubtitlesAndSourcesWithoutAddressesGiveNoPage() {
        #expect(DriveTitleDetailSource.make(detailInput(series, clicked: 0)) == nil)
        #expect(DriveTitleDetailSource.make(detailInput(series, clicked: 4)) == nil)
    }

    @Test func fileIDsAreStableAndFitInSixtyThreeBits() {
        let url = URL(string: detailBase + "a.mp4")!
        #expect(DriveTitleDetailSource.fileID(for: url) == DriveTitleDetailSource.fileID(for: url))
        #expect(DriveTitleDetailSource.fileID(for: url) < 0)
        #expect(DriveTitleDetailSource.fileID(for: url) == TitleDetailFile.ephemeralID(for: url))
        #expect(DriveTitleDetailSource.fileID(for: url) != DriveTitleDetailSource.fileID(for: URL(string: detailBase + "b.mp4")!))
    }

    @Test func sidecarsMatchByBaseNameOnly() {
        let entries = [detailEntry("Deep Sea S01E03.mp4"), detailEntry("Deep Sea S01E03.zh.srt", .subtitle), detailEntry("Deep Sea S01E030.srt", .subtitle),
                       detailEntry("deep sea s01e03.ass", .subtitle), detailEntry("Other.srt", .subtitle)]
        #expect(DriveTitleDetailSource.sidecars(for: entries[0], in: entries) == ["Deep Sea S01E03.zh.srt", "deep sea s01e03.ass"])
    }

    @Test func makeAsyncMatchesSynchronousDetailOutput() async throws {
        let clicked = series[3]
        let watch = [clicked.url: DriveWatchState(position: 600, duration: 1_440)]
        let sync = try #require(DriveTitleDetailSource.make(detailInput(series, clicked: 3, watch: watch)))
        let stableURLs = Dictionary(uniqueKeysWithValues: series.filter { $0.kind == .media }.map { ($0.id, $0.url) })
        let snapshot = DriveTitleDetailSource.Snapshot(driveName: "Home WebDAV", folderNames: ["Deep Sea", "S01"], entries: series, clicked: clicked,
                                                       stableURLs: stableURLs, watchStates: watch)
        let asyncOutput = try #require(await DriveTitleDetailSource.makeAsync(snapshot))
        #expect(asyncOutput.local == sync.local && asyncOutput.query == sync.query && asyncOutput.season == sync.season && asyncOutput.sidecars == sync.sidecars)
    }

    @Test func technicalFactsComeFromTheLibraryStateOfAPlayedFile() throws {
        let clicked = series[3]
        let state = DriveWatchState(duration: 1_440, videoWidth: 1920, videoHeight: 1080, audioTrackCount: 2, subtitleTrackCount: 1)
        let output = try #require(DriveTitleDetailSource.make(detailInput(series, clicked: 3, watch: [clicked.url: state])))
        let file = try #require(output.pinnedFile)
        #expect(file.technical.resolution?.width == 1920 && file.technical.audioTrackCount == 2 && file.technical.container == "mp4")
        #expect(DriveDetailText.metaLine(size: 1_900_000_000, file: file).hasSuffix(" · 1920 × 1080 · " + FL("\(2) 条音轨") + " · " + FL("1 条字幕")))
        let unknown = try #require(DriveTitleDetailSource.make(detailInput(series, clicked: 1)))
        #expect(DriveDetailText.metaLine(size: nil, file: unknown.pinnedFile) == "", "only the parts that are known")
    }
}

@Suite struct DriveDetailTextTests {
    @Test func sidecarLineListsThreeNamesThenTheCount() {
        #expect(DriveDetailText.sidecarLine([]) == nil)
        #expect(DriveDetailText.sidecarLine(["a.srt", "b.srt"]) == FL("同名字幕：\(verbatim: "a.srt" + FL("、") + "b.srt")"))
        let many = DriveDetailText.sidecarLine(["a", "b", "c", "d", "e"])
        #expect(many == FL("同名字幕：\(verbatim: ["a", "b", "c"].joined(separator: FL("、")) + " " + FL("等 \(5) 个"))"))
    }

    @Test func markButtonFollowsTheWatchedState() {
        #expect(DriveDetailText.markButton(watched: false).symbol == "checkmark" && DriveDetailText.markButton(watched: true).symbol == "checkmark.circle.fill")
        #expect(DriveDetailText.markButton(watched: false).title != DriveDetailText.markButton(watched: true).title)
    }

    @Test func eyebrowNamesTheDriveAndTheKind() {
        let series = TitleDetailLocal(titleKey: "k", displayTitle: "S", year: 2023, kind: .series, files: [], isDrive: true)
        #expect(TitleDetailCard.driveEyebrow(driveName: "Drive", local: series, tmdb: nil) == "Drive · " + FL("剧集", context: "series") + " · 2023")
        FlayerL10n.$override.withValue(.en) {
            #expect(TitleDetailCard.driveEyebrow(driveName: "Drive", local: series, tmdb: nil) == "Drive · Series · 2023")
        }
        let film = TitleDetailLocal(titleKey: "k", displayTitle: "F", year: 2020, kind: .film, files: [], isDrive: true)
        #expect(TitleDetailCard.driveEyebrow(driveName: "Drive", local: film, tmdb: nil) == "Drive · " + FL("电影") + " · 2020")
        let other = TitleDetailLocal(titleKey: "k", displayTitle: "F", kind: .other, files: [], isDrive: true)
        #expect(TitleDetailCard.driveEyebrow(driveName: "Drive", local: other, tmdb: nil) == "Drive · " + FL("视频"))
    }

    @Test func theClickedRowIsScrolledIntoViewOnlyWhenItIsFarDown() {
        #expect(!DriveDetailText.scrollsToPinned(index: 2) && DriveDetailText.scrollsToPinned(index: 9))
    }

    @Test func driveRowMenuHasMarkingAndCopyAndNoFinder() {
        typealias M = TitleDetailRowMenu
        #expect(M.entries(isMissing: false, offersFromStart: true, canReveal: false, marking: .init(isWatched: false)) == [.play, .playFromStart, .markWatched, .copyName])
        #expect(M.entries(isMissing: false, offersFromStart: false, canReveal: false, marking: .init(isWatched: true)) == [.play, .markUnwatched, .copyName])
        #expect(M.entries(isMissing: false, offersFromStart: false, canReveal: true) == [.play, .reveal], "a library row is unchanged")
    }

    @Test func driveRowsOutlineTheClickedFileAndSkipNextUpAndFinder() throws {
        let entries = [detailEntry("Deep Sea S01E01.mp4"), detailEntry("Deep Sea S01E02.mp4")]
        let output = try #require(DriveTitleDetailSource.make(detailInput(entries, clicked: 1)))
        let group = try #require(output.local.seasons.first)
        let rows = TitleDetailEpisodes.rows(group: group, local: output.local, season: nil, tmdbReady: false, missing: [])
        #expect(rows.map(\.isPinned) == [false, true] && rows.allSatisfy { $0.isDrive && !$0.canReveal && !$0.isNextUp })
        #expect(rows[1].caption == "Deep Sea S01E02.mp4", "the file name, not a host")

        // When matched episode names are present on a drive detail page, listing facts feed the episode row's second line.
        let season = TMDBSeasonDetails(seasonNumber: 1, name: nil, overview: nil, airDate: nil, poster: nil,
                                       episodes: [TMDBEpisodeDetails(number: 1, name: "Arrival", overview: nil, airDate: nil, runtimeMinutes: nil, still: nil),
                                                  TMDBEpisodeDetails(number: 2, name: "Dive", overview: nil, airDate: nil, runtimeMinutes: nil, still: nil)])
        let matchedRows = TitleDetailEpisodes.rows(group: group, local: output.local, season: season, tmdbReady: true, missing: [],
                                                   driveFacts: { _ in "400 MB · 24 分钟 · 修改于 11月18日" })
        #expect(matchedRows[0].caption == "400 MB · 24 分钟 · 修改于 11月18日")
    }

    @Test func driveDetailLeavesFractionalRecapsAndOVAsUntouchedWithoutSpecialsTabOrSeasonZeroCrossMatch() throws {
        func encodedEntry(_ name: String) -> NetworkShareEntry {
            var comps = URLComponents(string: "https://drive.example")!
            comps.path = "/dav/（2006）星环战记/S01/\(name)"
            return NetworkShareEntry(url: comps.url!, name: name, kind: .media, size: 500_000_000, modified: nil)
        }
        let ep1 = encodedEntry("【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv")
        let ep2 = encodedEntry("【S01】【02】【转折】【HEVC 3840×2160P FLAC】.mkv")
        let recap = encodedEntry("【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv")
        let ova = encodedEntry("【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv")
        let entries = [ep1, ep2, recap, ova]

        let output = try #require(DriveTitleDetailSource.make(detailInput(entries, clicked: 0, folders: ["（2006）星环战记", "S01"])))
        let local = output.local
        #expect(local.isDrive && local.kind == .series)
        #expect(local.files.allSatisfy { !$0.isSpecial && $0.fractionalEpisode == nil && $0.specialTag == nil })
        #expect(!local.seasons.contains { $0.id == .specials }, "drive detail does not create a .specials season tab")

        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "8.5 面具之轨迹", overview: "总集篇", airDate: "2006-12-08", runtimeMinutes: 24, still: nil),
        ])
        for group in local.seasons {
            let rows = TitleDetailEpisodes.rows(group: group, local: local, season: group.id == .unnumbered ? season0 : nil, tmdbReady: true, missing: [])
            if group.id == .unnumbered {
                #expect(rows.count == 2)
                #expect(rows.allSatisfy { $0.overview == .none && $0.still == nil }, "drive unnumbered recap/OVA rows never cross-match TMDB Season 0")
                #expect(rows.contains { $0.title.contains("08.5") } && rows.contains { $0.title.contains("OVA") })
            }
        }

        // Directly exercise the `!local.isDrive` gate in `TitleDetailEpisodes.rows` with a `.specials` group
        // whose files would otherwise match via Tier 2 (8.5), Tier 3 (星之梦境), and Tier 4 (sole unnamed OVA).
        let still = try #require(TMDBDetailImage(kind: .still, path: "/drive_s0.jpg"))
        let driveSpecialFiles = [
            TitleDetailFile(id: -10, url: recap.url, title: recap.name, season: 0, episode: nil,
                            episodeTitle: "面具 の 轨迹", isSpecial: true, fractionalEpisode: "8.5"),
            TitleDetailFile(id: -11, url: ova.url, title: "【S01】【OVA】【星之梦境】.mkv", season: 0, episode: nil,
                            episodeTitle: "星之梦境", isSpecial: true, specialTag: "OVA"),
        ]
        let driveSpecialLocal = TitleDetailLocal(
            titleKey: "drive:star", displayTitle: "星环战记", year: 2006, kind: .series,
            files: driveSpecialFiles, isDrive: true
        )
        let driveSpecialGroup = TitleDetailSeason(id: .specials, episodes: driveSpecialFiles)
        let multiSeason0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "8.5 面具之轨迹", overview: "总集篇", airDate: "2006-12-08", runtimeMinutes: 24, still: still),
            .init(number: 2, name: "星之梦境", overview: "梦境特别篇", airDate: "2007-05-01", runtimeMinutes: 25, still: still),
        ])
        let blockedMulti = TitleDetailEpisodes.rows(
            group: driveSpecialGroup, local: driveSpecialLocal, season: multiSeason0, tmdbReady: true, missing: [],
            tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 0, episodeCount: 2)], tmdbTitles: ["星环战记"]
        )
        #expect(blockedMulti.count == 2)
        #expect(blockedMulti.allSatisfy { $0.overview == .none && $0.still == nil },
                "!local.isDrive blocks Tier 2 and Tier 3 matching on .specials")
        #expect(blockedMulti[0].title != "第 8.5 集 · 面具之轨迹" && blockedMulti[1].title == "【S01】【OVA】【星之梦境】.mkv")

        let soleDriveOVA = TitleDetailFile(id: -12, url: ova.url, title: ova.name, season: 0, isSpecial: true, specialTag: "OVA")
        let soleDriveLocal = TitleDetailLocal(
            titleKey: "drive:sky", displayTitle: "晴空物语", year: 2007, kind: .series,
            files: [soleDriveOVA], isDrive: true
        )
        let soleDriveGroup = TitleDetailSeason(id: .specials, episodes: [soleDriveOVA])
        let soleSeason0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "晴空物语 OVA", overview: "夏日特别篇", airDate: "2008-09-26", runtimeMinutes: 42, still: still),
        ])
        let blockedSole = TitleDetailEpisodes.rows(
            group: soleDriveGroup, local: soleDriveLocal, season: soleSeason0, tmdbReady: true, missing: [],
            tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 0, episodeCount: 1)], tmdbTitles: ["晴空物语"]
        )
        #expect(blockedSole.count == 1)
        #expect(blockedSole[0].title == ova.name && blockedSole[0].overview == .none && blockedSole[0].still == nil,
                "!local.isDrive blocks Tier 4 matching on .specials")
    }
}

@MainActor private func detailYieldUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<3_000 { if condition() { return }; await Task.yield() }
    throw MPVBackendError.timedOut
}

@MainActor private final class DetailManualSleeper {
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private(set) var requested: [Duration] = []
    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func release() { let next = waiting; waiting = []; for item in next { item.resume() } }
}

@MainActor @Suite struct DriveDetailStateTests {
    @MainActor private struct Rig {
        let state: NASBrowserState
        let entries: [NetworkShareEntry]
        let watch: FakeDriveWatchStore
        let pictures: FakeDrivePictureService
        let sleeper: DetailManualSleeper
        let opened: Opened
        @MainActor final class Opened { var requests: [FlayerOpenRequest] = [] }

        init(history: Bool = true, noticeAcknowledged: Bool = true, lookup: any DriveOnlineLookup = FakeDriveOnlineLookup(),
             pictures: FakeDrivePictureService = FakeDrivePictureService()) throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveDetail-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let opened = Opened()
            let sleeper = DetailManualSleeper()
            let environment = NASBrowserEnvironment(
                mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { opened.requests.append($0) },
                openItem: { _, _ in }, loadSubtitle: { _ in },
                makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
                probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] },
                sleep: { try await sleeper.sleep($0) })
            let watch = FakeDriveWatchStore()
            state = NASBrowserState(environment: environment, services: DriveBrowserServices(listing: FakeDriveListing(), watch: watch, pictures: pictures, lookup: lookup))
            entries = [detailEntry("Extras", .folder, size: nil), detailEntry("Deep Sea S01E01.mp4"), detailEntry("Deep Sea S01E02.mp4"), detailEntry("Deep Sea S01E02.zh.srt", .subtitle)]
            let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
            state.seedForSnapshot(selection: .drive("webdav-home"), path: [.init(title: "Home", target: .remote(root)), .init(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/dav/Deep%20Sea/")!))),
                                                                              .init(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: detailBase)!)))], files: entries)
            state.recordsHistory = { history }
            state.lookupPolicy = { DrivePicturePolicy(persistHistory: history, onlineMatching: true, onlineNoticeAcknowledged: noticeAcknowledged) }
            self.watch = watch; self.pictures = pictures; self.sleeper = sleeper; self.opened = opened
        }
    }

    @Test func showDetailIsALevelAboveTheFolderAndGoUpReturnsToIt() throws {
        let rig = try Rig()
        rig.state.showDetail(rig.entries[2])
        #expect(rig.state.detail?.entry == rig.entries[2] && rig.state.detail?.binding.local.pinnedFileID != nil)
        rig.state.goUp()
        #expect(rig.state.detail == nil && rig.state.path.count == 3, "back to the folder, which stays listed")
        rig.state.goUp()
        #expect(rig.state.path.count < 3, "up one level from the folder")
    }

    @Test func foldersAndSubtitlesOpenNoPage() throws {
        let rig = try Rig()
        rig.state.showDetail(rig.entries[0]); rig.state.showDetail(rig.entries[3])
        #expect(rig.state.detail == nil)
    }

    @Test func leavingTheSourceOrLosingTheFileClosesThePage() throws {
        let rig = try Rig()
        rig.state.showDetail(rig.entries[1])
        rig.state.goRoot()
        #expect(rig.state.detail == nil)
    }

    @Test func playingThroughThePageOpensTheFileFromStartOrResume() async throws {
        let rig = try Rig()
        rig.state.showDetail(rig.entries[2])
        let binding = try #require(rig.state.detail?.binding)
        let file = try #require(binding.pinnedFile)
        #expect(file.playFromStartRequest.startTime == 0 && file.continueRequest.startTime == nil)
    }

    @Test func markingFromThePageWritesThroughTheSeamAndTheReadingFollows() async throws {
        let rig = try Rig()
        rig.state.showDetail(rig.entries[2])
        let binding = try #require(rig.state.detail?.binding)
        let file = try #require(binding.pinnedFile)
        binding.mark(fileID: file.id, watched: true)
        try await detailYieldUntil { rig.state.detail?.binding.pinnedFile?.watched == true }
        #expect(binding.pinnedFile?.watched == true)
    }

    @Test func markingIsRefusedWithHistoryOffAndTheMenuItemMarksTheClickedFile() throws {
        let off = try Rig(history: false)
        off.state.showDetail(off.entries[2])
        #expect(off.state.markMenu(in: off.entries).isEnabled == false)
        let on = try Rig()
        on.state.showDetail(on.entries[2])
        #expect(on.state.markMenu(in: on.entries) == (markWatched: true, isEnabled: true))
    }

    @Test func lookupMapsEachOutcomeToTheLibraryPagesMessages() async throws {
        let query = DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series)!
        let lookup = FakeDriveOnlineLookup()
        let rig = try Rig(lookup: lookup)
        #expect(await rig.state.lookupDetail(query: query, season: 1, isSeries: true).enrichment == .none(.noMatch))
        #expect(await rig.state.lookupDetail(query: nil, season: nil, isSeries: false).enrichment == nil)
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2019, overview: "Text", poster: nil, backdrop: nil, hasEpisodeStills: true)), for: query)
        lookup.setEpisodes([DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)], providerID: "1", season: 1)
        let result = await rig.state.lookupDetail(query: query, season: 1, isSeries: true)
        guard case .ready(let details, _)? = result.enrichment else { Issue.record("not matched"); return }
        #expect(details.overview == "Text" && result.seasons[1]?.episodes.first?.name == "Arrival")
        #expect(lookup.sentQueries.allSatisfy { $0 == query }, "only title, kind and year are sent")
    }

    @Test func matchedDetailsFeedCastAndInformationSectionsAndProfileImages() async throws {
        let query = DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series)!
        let profile = try #require(TMDBDetailImage(kind: .profile, path: "/actor1.jpg"))
        var full = TMDBTitleDetails()
        full.title = "Deep Sea"
        full.originalTitle = "Deep Sea Original"
        full.overview = "Under the shelf."
        full.releaseDate = "2023-04-12"
        full.genres = [TMDBGenre(id: 1, name: "Documentary")]
        full.creators = [TMDBPerson(id: 1, name: "A. Creator", profile: nil)]
        full.productionCountries = [TMDBProductionCountry(code: "JP", name: "Japan")]
        full.cast = [TMDBCastMember(id: 1, name: "Lin", character: "Captain", profile: profile)]

        let lookup = FakeDriveOnlineLookup()
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                                    overview: "Under the shelf.", poster: nil, backdrop: nil, hasEpisodeStills: true, details: full)), for: query)
        let rig = try Rig(lookup: lookup)
        rig.state.showDetail(rig.entries[2])
        let binding = try #require(rig.state.detail?.binding)
        let model = TitleDetailModel(drive: binding)
        await model.run()

        let cast = TitleDetailCast.items(model.tmdb)
        let info = TitleDetailInfo.rows(local: model.local, tmdb: model.tmdb)
        #expect(cast.count == 1 && cast[0].name == "Lin")
        #expect(info.contains { $0.value == "Documentary" })
        #expect(info.contains { $0.value == "A. Creator" })
        #expect(info.contains { $0.value == "Japan" })
        try await detailYieldUntil { model.images[profile] != nil }
        #expect(lookup.fetchedImages.contains(DriveArtworkRef(provider: "tmdb", id: "profile:/actor1.jpg")))
    }

    @Test func lookupShowsOverviewBeforeCastPortraitsLandAndCancelsOnStop() async throws {
        final class GatedImageLookup: DriveOnlineLookup, @unchecked Sendable {
            let match: DriveLookupMatch
            private let lock = NSLock()
            private var gates: [(ref: DriveArtworkRef, cont: CheckedContinuation<Data?, Never>)] = []
            private(set) var fetchedRefs: [DriveArtworkRef] = []
            init(match: DriveLookupMatch) { self.match = match }
            func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome { .matched(match) }
            func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] {
                [DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)]
            }
            func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        lock.lock()
                        fetchedRefs.append(ref)
                        if Task.isCancelled {
                            lock.unlock()
                            cont.resume(returning: nil)
                        } else {
                            gates.append((ref, cont))
                            lock.unlock()
                        }
                    }
                } onCancel: {
                    self.cancelAll()
                }
            }
            var waitingRefs: [DriveArtworkRef] { lock.lock(); defer { lock.unlock() }; return gates.map(\.ref) }
            func release(ref: DriveArtworkRef, data: Data?) {
                lock.lock()
                let matched = gates.filter { $0.ref == ref }
                gates.removeAll { $0.ref == ref }
                lock.unlock()
                for item in matched { item.cont.resume(returning: data) }
            }
            func cancelAll() {
                lock.lock(); let all = gates; gates = []; lock.unlock()
                for item in all { item.cont.resume(returning: nil) }
            }
        }

        let p1 = try #require(TMDBDetailImage(kind: .profile, path: "/cast1.jpg"))
        let p2 = try #require(TMDBDetailImage(kind: .profile, path: "/cast2.jpg"))
        var details = TMDBTitleDetails()
        details.title = "Deep Sea"
        details.overview = "Overview arrives first."
        details.cast = [
            TMDBCastMember(id: 1, name: "A", character: "Captain", profile: p1),
            TMDBCastMember(id: 2, name: "B", character: "Diver", profile: p2),
        ]
        let match = DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                     overview: "Overview arrives first.", poster: nil, backdrop: nil, hasEpisodeStills: true, details: details)
        let gated = GatedImageLookup(match: match)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-ProgLookup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let state = NASBrowserState(environment: env, services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: FakeDrivePictureService(), lookup: gated))
        state.lookupPolicy = { DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true) }
        let entries = [detailEntry("Deep Sea S01E01.mp4"), detailEntry("Deep Sea S01E02.mp4")]
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"),
                              path: [.init(title: "Home", target: .remote(root)),
                                     .init(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/dav/Deep%20Sea/")!))),
                                     .init(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: detailBase)!)))],
                              files: entries)
        state.showDetail(entries[0])
        let model = TitleDetailModel(drive: try #require(state.detail?.binding))

        // run() returns with overview and episode titles ready BEFORE cast portraits complete.
        await model.run()
        #expect(model.tmdb?.overview == "Overview arrives first.")
        #expect(model.seasonData[1]?.episodes.first?.name == "Arrival")
        #expect(model.images.isEmpty, "overview and episodes do not wait for portraits")

        // First portrait lands while the second is still pending.
        let ref1 = DriveArtworkRef(provider: "tmdb", id: "profile:/cast1.jpg")
        try await detailYieldUntil { gated.waitingRefs.contains(ref1) }
        let png = DriveFakePictures.picture(.onlineStill, seed: "cast1").imageData
        gated.release(ref: ref1, data: png)
        try await detailYieldUntil { model.images[p1] != nil }
        #expect(model.images[p2] == nil)

        // Stopping the model cancels remaining portrait tasks.
        model.stop()
        try await detailYieldUntil { gated.waitingRefs.isEmpty }
        #expect(model.images[p2] == nil)
    }

    @Test func largeFolderShowDetailBuildsInitialReadingSynchronouslyAndPopulatesSiblingsInOrder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-LargeDetail-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let watch = FakeDriveWatchStore()
        let state = NASBrowserState(environment: env, services: .fakes(watch: watch))
        let entries = (1...600).map { detailEntry(String(format: "Deep Sea S01E%03d.mp4", $0)) }
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"),
                              path: [.init(title: "Home", target: .remote(root)),
                                     .init(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: "https://drive.example/dav/Deep%20Sea/")!))),
                                     .init(title: "S01", target: .remote(RemoteDriveFolder(url: URL(string: detailBase)!)))],
                              files: entries)
        state.showDetail(entries[0])
        let binding = try #require(state.detail?.binding)
        #expect(binding.local.files.count == 1, "initial large-folder click builds cheaply from clicked entry synchronously")
        await state.detailRefreshTask?.value
        #expect(binding.local.files.count == 600 && binding.local.kind == .series && binding.canLookUp)
        // Overlapping refreshDetail increments sequence so only the newest state lands.
        let seqBefore = state.detailRefreshSequence
        state.refreshDetail()
        watch.setRow(DriveWatchState(watched: true), for: entries[0].url.absoluteString)
        state.refreshWatchStates()
        try await detailYieldUntil { state.watchState(of: entries[0])?.watched == true }
        await state.detailRefreshTask?.value
        #expect(binding.pinnedFile?.watched == true && state.detailRefreshSequence > seqBefore)
    }

    @Test func detailLookupRestartsWhenFullReadingChangesQueryAndClosuresCaptureOwnBinding() async throws {
        final class RestartingLookup: DriveOnlineLookup, @unchecked Sendable {
            private let lock = NSLock()
            private var filmGate: CheckedContinuation<DriveLookupOutcome, Never>?
            private var queries: [DriveLookupQuery] = []
            private var cancelled = false

            var sentQueries: [DriveLookupQuery] { lock.withLock { queries } }
            var filmInFlight: Bool { lock.withLock { filmGate != nil } }
            var filmWasCancelled: Bool { lock.withLock { cancelled } }

            func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome {
                lock.withLock { queries.append(query) }
                if query.kind == .film {
                    return await withTaskCancellationHandler {
                        await withCheckedContinuation { cont in
                            lock.withLock { filmGate = cont }
                        }
                    } onCancel: {
                        let cont = lock.withLock { () -> CheckedContinuation<DriveLookupOutcome, Never>? in
                            cancelled = true
                            let c = filmGate; filmGate = nil; return c
                        }
                        cont?.resume(returning: .noMatch)
                    }
                }
                var details = TMDBTitleDetails()
                details.title = query.title
                details.overview = "Series overview for \(query.title)."
                let match = DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: query.title, year: 2023,
                                             overview: details.overview, poster: nil, backdrop: nil, hasEpisodeStills: true, details: details)
                return .matched(match)
            }

            func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] {
                [DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)]
            }
            func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? { nil }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-RestartLookup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lookup = RestartingLookup()
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let state = NASBrowserState(environment: env, services: DriveBrowserServices(listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: FakeDrivePictureService(), lookup: lookup))
        state.lookupPolicy = { DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true) }
        let filmEntry = detailEntry("Bonus Preview (2020).mp4")
        let entries = [filmEntry] + (1...600).map { detailEntry(String(format: "Deep Sea S01E%03d.mp4", $0)) }
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(selection: .drive("webdav-home"),
                              path: [.init(title: "Home", target: .remote(root)),
                                     .init(title: "Deep Sea", target: .remote(RemoteDriveFolder(url: URL(string: detailBase)!)))],
                              files: entries)

        // 1. Clicked-only reading guesses .film; full reading arrives while film lookup is in flight and switches to .series.
        let initialLevel = try #require(state.makeDetailLevel(for: filmEntry, initialOnly: true))
        let binding = initialLevel.binding
        #expect(binding.local.kind == .film && binding.query?.kind == .film)
        let model = TitleDetailModel(drive: binding)
        let runTask = Task { await model.run() }
        try await detailYieldUntil { lookup.filmInFlight }
        let fullOutput = try #require(state.detailOutput(for: filmEntry))
        #expect(fullOutput.local.kind == .series && fullOutput.query?.kind == .series)
        binding.update(fullOutput)
        try await detailYieldUntil { lookup.filmWasCancelled && model.tmdb?.overview == "Series overview for Deep Sea." }
        #expect(model.seasonData[1]?.episodes.first?.name == "Arrival")
        await runTask.value

        // 2. A binding's closures capture their own binding, not state.detail?.binding.
        let filmLevelA = try #require(state.makeDetailLevel(for: filmEntry, initialOnly: true))
        state.detail = try #require(state.makeDetailLevel(for: entries[1], initialOnly: false))
        #expect(filmLevelA.binding.query?.title == "Bonus Preview" && state.detail?.binding.query?.title == "Deep Sea")
        let countBefore = lookup.sentQueries.count
        let staleLookupTask = Task { await filmLevelA.binding.lookup() }
        try await detailYieldUntil { lookup.sentQueries.count > countBefore }
        #expect(lookup.sentQueries.last?.title == "Bonus Preview" && lookup.sentQueries.last?.kind == .film)
        staleLookupTask.cancel()
        _ = await staleLookupTask.value
    }

    @Test func markWatchedAccessibilityActionIsAttachedOnlyWhenRowMarkingIsEnabled() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Flayer/Flayer/Chrome/TitleDetailRows.swift"), encoding: .utf8)
        let occurrences = source.components(separatedBy: "FL(\"标记为未看\") : FL(\"标记为已看\")").count - 1
        #expect(occurrences == 1, "only RowMarkAccessibilityAction registers the mark-watched accessibility action")
        #expect(source.contains("private struct RowMarkAccessibilityAction: ViewModifier") && source.contains("if enabled {"))
        #expect(source.contains("(row.isDrive || markingOn)"), "Home rows do not offer the VoiceOver mark-watched action while history recording is off")
    }

    @Test func detailRowPicturesObey250MsDelaySharedGateCancelOnDisappearAndStayBounded() async throws {
        let pictures = FakeDrivePictureService()
        let rig = try Rig(pictures: pictures)
        rig.state.showDetail(rig.entries[2])
        let binding = try #require(rig.state.detail?.binding)
        let model = TitleDetailModel(drive: binding)
        let first = try #require(model.local.files.first)
        let second = try #require(model.local.files.last)
        let row1 = try #require(model.drivePicture(for: first.id, order: 0))
        let row2 = try #require(model.drivePicture(for: second.id, order: 1))

        // Row 1 disappears within 250 ms: makes no request.
        row1.appear()
        try await detailYieldUntil { rig.sleeper.requested.count == 1 }
        #expect(rig.sleeper.requested == [DriveTilePicture.visibleDelay] && pictures.requests.isEmpty)
        row1.disappear()
        rig.sleeper.release()
        for _ in 0..<40 { await Task.yield() }
        #expect(pictures.requests.isEmpty)

        // Row 2 stays visible past 250 ms, loads through the shared gate, drops decoded image on disappear, and never populates model.frames.
        row2.appear()
        try await detailYieldUntil { rig.sleeper.requested.count == 2 }
        rig.sleeper.release()
        try await detailYieldUntil { row2.state.isFinal && row2.image != nil }
        #expect(pictures.requests.count == 1 && model.frames.isEmpty, "detail row pictures stay outside unbounded frames dictionary")
        row2.disappear()
        #expect(row2.image == nil, "decoded image dropped on disappear")
        row2.appear()
        try await detailYieldUntil { row2.image != nil }
        #expect(pictures.requests.count == 1, "re-appearing row takes decoded image back from 48 MB cache without re-requesting")
        model.stop()
        #expect(row2.image == nil)
    }

    @Test func openFailureSurfacesOnDriveFolderAndDetailInBothHosts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveOpenFail-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = try PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("q.json")),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("lib.sqlite")))
        let session = FlayerSession(controller: coordinator)
        #expect(DriveBrowserView.openFailure(session: session, host: .page) == nil)
        #expect(DriveBrowserView.openFailure(session: session, host: .overlay) == nil)

        // Failed open clears media: session.openFailure shows on both page and overlay hosts.
        let failure = FlayerError(category: .fileNotFound, message: "Missing", detail: "HTTP 404")
        session.model.phase = .failed(failure)
        #expect(DriveBrowserView.openFailure(session: session, host: .page) == failure)
        #expect(DriveBrowserView.openFailure(session: session, host: .overlay) == failure)

        // While another video keeps playing in overlay host, reporting an open error surfaces via currentError in overlay host.
        session.model.media = FlayerMediaInfo(title: "Playing", sourceURL: URL(fileURLWithPath: "/tmp/playing.mp4"), isLive: false, engine: .mpv, renderer: "Test")
        session.model.phase = .playing
        session.report(failure)
        #expect(DriveBrowserView.openFailure(session: session, host: .page) == nil)
        #expect(DriveBrowserView.openFailure(session: session, host: .overlay) == failure)
        await coordinator.shutdown(); coordinator.library.close()
    }

    @Test func driveBrowserMakesNoFolderOrDetailLookupBeforeNoticeAcknowledgementAndLooksUpAfter() async throws {
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        let folderQuery = try #require(DriveFolderLookupRule.query(forFolderName: "Deep Sea (2023)", parents: []))
        let lookup = FakeDriveOnlineLookup()
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                                    overview: "Under the shelf.", poster: nil, backdrop: DriveArtworkRef(provider: "tmdb", id: "backdrop:/ds.jpg"),
                                                    hasEpisodeStills: true)), for: query)
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                                    backdrop: DriveArtworkRef(provider: "tmdb", id: "backdrop:/ds.jpg"),
                                                    hasEpisodeStills: false)), for: folderQuery)
        lookup.setEpisodes([DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)], providerID: "1", season: 1)

        var prefs = FlayerPreferences()
        // Legacy v1 dismissal flag alone does NOT count as acknowledging v2.
        prefs.onlinePosterNoticeDismissed = true
        prefs.onlinePosterNoticeVersion = 0

        let rig = try Rig(noticeAcknowledged: false, lookup: lookup)
        rig.state.browserDidAppear()
        rig.state.lookupPolicy = { DrivePicturePolicy(preferences: prefs, networkMediaOpen: false) }
        rig.state.applyPicturePolicy(DrivePicturePolicy(preferences: prefs, networkMediaOpen: false))

        // 1. Before v2 acknowledgement: detail lookup, image lookup and folder backdrop make zero requests.
        let beforeDetail = await rig.state.lookupDetail(query: query, season: 1, isSeries: true)
        #expect(beforeDetail.enrichment == nil)
        #expect(await rig.state.fetchLookupImage(DriveArtworkRef(provider: "tmdb", id: "backdrop:/ds.jpg")) == nil)
        let folderEntry = detailEntry("Deep Sea (2023)", .folder, size: nil)
        let folderPic = try #require(rig.state.folderPictureModel(for: folderEntry))
        folderPic.appear()
        rig.sleeper.release()
        for _ in 0..<40 { await Task.yield() }
        #expect(lookup.sentQueries.isEmpty && lookup.fetchedImages.isEmpty)

        // 2. After v2 acknowledgement: policy allows lookup and folder, backdrop and detail lookups succeed.
        prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        rig.state.applyPicturePolicy(DrivePicturePolicy(preferences: prefs, networkMediaOpen: false))
        try await detailYieldUntil { !rig.sleeper.requested.isEmpty }
        rig.sleeper.release()
        try await detailYieldUntil { !lookup.sentQueries.isEmpty && rig.state.episodeTitles[1] == "Arrival" }
        let afterDetail = await rig.state.lookupDetail(query: query, season: 1, isSeries: true)
        guard case .ready(let details, _)? = afterDetail.enrichment else {
            Issue.record("Expected matched details after v2 notice acknowledgement")
            return
        }
        #expect(details.overview == "Under the shelf.")
        #expect(afterDetail.seasons[1]?.episodes.first?.name == "Arrival")
    }

    @Test func enablingOnlineMatchingWhileBrowserIsClosedDefersLookupUntilBrowserReappears() async throws {
        // behaviour:F5: enabling online matching in Settings while the browser is closed must not send
        // a lookup for the last-browsed folder until the browser returns on screen.
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        let lookup = FakeDriveOnlineLookup()
        lookup.setOutcome(.matched(DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                                    overview: "Under the shelf.", poster: nil, backdrop: nil, hasEpisodeStills: true)), for: query)
        lookup.setEpisodes([DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)], providerID: "1", season: 1)

        var prefs = FlayerPreferences()
        prefs.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        prefs.onlinePosterMatching = false

        let rig = try Rig(lookup: lookup)
        rig.state.lookupPolicy = { DrivePicturePolicy(preferences: prefs, networkMediaOpen: false) }
        rig.state.browserDidAppear()
        rig.state.applyPicturePolicy(DrivePicturePolicy(preferences: prefs, networkMediaOpen: false))
        // User leaves the browser while it still retains the last folder.
        rig.state.endBrowserSession()

        // User turns online matching on in Settings while the browser is closed.
        prefs.onlinePosterMatching = true
        rig.state.applyPicturePolicy(DrivePicturePolicy(preferences: prefs, networkMediaOpen: false))
        for _ in 0..<40 { await Task.yield() }
        #expect(lookup.sentQueries.isEmpty, "no folder lookup may fire while the browser is closed")
        #expect(rig.pictures.appliedPolicies.last?.allowsOnlineLookup == true, "picture service still receives policy immediately")

        // User opens the browser again: lookups start now.
        rig.state.browserDidAppear()
        rig.state.applyPicturePolicy(DrivePicturePolicy(preferences: prefs, networkMediaOpen: false))
        try await detailYieldUntil { !lookup.sentQueries.isEmpty && rig.state.episodeTitles[1] == "Arrival" }
    }

    @Test func returningToBrowserRestartsCancelledInFlightLookupOnceNotOnEveryAppear() async throws {
        // Leaving the browser while a folder lookup is in flight cancels it; returning with the policy
        // already allowed restarts it once, whereas a finished lookup with empty titles is not re-run on reappear.
        actor GatedLookup: DriveOnlineLookup {
            var lookupCount = 0
            let blockFirst: Bool
            let outcome: DriveLookupOutcome
            let episodes: [DriveEpisodeStill]
            private var firstStarted = false
            private var startedWaiter: CheckedContinuation<Void, Never>?
            private var gateReleased = false
            private var gateWaiter: CheckedContinuation<Void, Never>?

            init(blockFirst: Bool, outcome: DriveLookupOutcome, episodes: [DriveEpisodeStill]) {
                self.blockFirst = blockFirst
                self.outcome = outcome
                self.episodes = episodes
            }

            func waitForFirstStart() async {
                if firstStarted { return }
                await withCheckedContinuation { startedWaiter = $0 }
            }

            func releaseGate() {
                gateReleased = true
                gateWaiter?.resume()
                gateWaiter = nil
            }

            func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome {
                lookupCount += 1
                if lookupCount == 1 && blockFirst {
                    firstStarted = true
                    startedWaiter?.resume()
                    startedWaiter = nil
                    if !gateReleased {
                        await withCheckedContinuation { gateWaiter = $0 }
                    }
                }
                return outcome
            }

            func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] {
                episodes
            }

            func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? { nil }
        }

        let match = DriveLookupMatch(titleKey: "deepsea", provider: "tmdb", providerID: "1", title: "Deep Sea", year: 2023,
                                     overview: "Under the shelf.", poster: nil, backdrop: nil, hasEpisodeStills: true)
        let gated = GatedLookup(blockFirst: true, outcome: .matched(match),
                                episodes: [DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)])
        let allowed = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)

        // Part A: lookup is cancelled in flight by endBrowserSession; returning with policy already allowed restarts it once.
        let rig = try Rig(lookup: gated)
        rig.state.lookupPolicy = { allowed }
        rig.state.browserDidAppear()
        rig.state.applyPicturePolicy(allowed)
        await gated.waitForFirstStart()
        #expect(rig.state.currentLookupTask != nil)

        rig.state.endBrowserSession()
        await gated.releaseGate()
        #expect(rig.state.episodeTitles.isEmpty)

        rig.state.browserDidAppear()
        rig.state.applyPicturePolicy(allowed)
        try await detailYieldUntil { rig.state.episodeTitles[1] == "Arrival" }
        #expect(await gated.lookupCount == 2)

        // Part B: a lookup that already completed with empty titles is NOT re-run on subsequent appear cycles.
        let unmatched = GatedLookup(blockFirst: false, outcome: .noMatch, episodes: [])
        let rig2 = try Rig(lookup: unmatched)
        rig2.state.lookupPolicy = { allowed }
        rig2.state.browserDidAppear()
        rig2.state.applyPicturePolicy(allowed)
        try await detailYieldUntil { rig2.state.currentLookupTask == nil }
        #expect(await unmatched.lookupCount == 1 && rig2.state.episodeTitles.isEmpty)

        for _ in 0..<2 {
            rig2.state.endBrowserSession()
            rig2.state.browserDidAppear()
            rig2.state.applyPicturePolicy(allowed)
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(await unmatched.lookupCount == 1, "completed empty lookup must not restart on every appear")
        #expect(rig2.state.currentLookupTask == nil)

        // Part C (Q3): calling endBrowserSession() twice in a row after cancelling an in-flight lookup
        // must preserve the pending restart flag so the lookup still restarts once on appear.
        let doubleEnd = GatedLookup(blockFirst: true, outcome: .matched(match),
                                    episodes: [DriveEpisodeStill(episode: 1, title: "Arrival", still: nil)])
        let rig3 = try Rig(lookup: doubleEnd)
        rig3.state.lookupPolicy = { allowed }
        rig3.state.browserDidAppear()
        rig3.state.applyPicturePolicy(allowed)
        await doubleEnd.waitForFirstStart()
        rig3.state.endBrowserSession()
        rig3.state.endBrowserSession()
        await doubleEnd.releaseGate()
        rig3.state.browserDidAppear()
        rig3.state.applyPicturePolicy(allowed)
        try await detailYieldUntil { rig3.state.episodeTitles[1] == "Arrival" }
        #expect(await doubleEnd.lookupCount == 2)
    }

    @Test func detailEpisodeRowStillsRefreshInPlaceAfterNoticeAcknowledgement() async throws {
        // consent:N4: episode-row pictures on an open detail page that already settled on a drive frame
        // reset and load online stills after acknowledging the notice without reopening the page.
        let pictures = FakeDrivePictureService()
        let rig = try Rig(noticeAcknowledged: false, pictures: pictures)
        rig.state.browserDidAppear()
        let entry = rig.entries[1]
        let folder = try #require(rig.state.currentFolderRef)
        let identity = try #require(rig.state.services?.listing.identity(for: entry, in: folder))

        pictures.script(.loading, for: identity)
        rig.state.showDetail(entry)
        let binding = try #require(rig.state.detail?.binding)
        let model = TitleDetailModel(drive: binding)
        let first = try #require(model.local.files.first)
        let row = try #require(model.drivePicture(for: first.id, order: 0))

        // Before acknowledgement: row settles on a drive frame.
        row.appear()
        try await detailYieldUntil { rig.sleeper.requested.count == 1 }
        rig.sleeper.release()
        try await detailYieldUntil { !pictures.requests.isEmpty }
        pictures.resolve(identity, with: .picture(DriveFakePictures.picture(.driveFrame, seed: "frame-before")))
        try await detailYieldUntil {
            if case .picture(let pic) = row.state { return pic.kind == .driveFrame }
            return false
        }

        // User acknowledges the notice on the open detail page: online still replaces the frame in place.
        let still = DriveFakePictures.picture(.onlineStill, seed: "still-after")
        pictures.script(.picture(still), for: identity)
        rig.state.lookupPolicy = { DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true) }
        let revBefore = rig.state.onlineLookupAllowedRevision
        rig.state.applyPicturePolicy(DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true))
        #expect(rig.state.onlineLookupAllowedRevision == revBefore + 1)
        model.resetDriveRowPicturesForOnlineLookup()
        try await detailYieldUntil { rig.sleeper.requested.count >= 2 }
        rig.sleeper.release()
        try await detailYieldUntil {
            if case .picture(let pic) = row.state { return pic.kind == .onlineStill }
            return false
        }
        model.stop()
    }

    @Test func successfulPlaybackClearsNoDataMemoryAndReReadsTileAndDetail() async throws {
        // tog:S2: playing a file after a no-data picture failure (via detail "仍然播放" or double-click/Return)
        // clears its 24 h no-data failure memory so the tile and detail re-read cleanly.
        let pictures = FakeDrivePictureService()
        let rig = try Rig(pictures: pictures)
        let entry = rig.entries[2]
        let folder = try #require(rig.state.currentFolderRef)
        let identity = try #require(rig.state.services?.listing.identity(for: entry, in: folder))
        pictures.script(.loading, for: identity)

        // Tile observes .noData first.
        let tile = try #require(rig.state.pictureModel(for: entry, order: 0))
        tile.appear()
        try await detailYieldUntil { !rig.sleeper.requested.isEmpty }
        rig.sleeper.release()
        try await detailYieldUntil { !pictures.requests.isEmpty }
        pictures.resolve(identity, with: .noData)
        try await detailYieldUntil { tile.state == .noData }
        #expect(rig.state.failedPictures == 1)

        // Detail page opens on the same file.
        rig.state.showDetail(entry)
        let revisionBefore = rig.state.clearedNoDataRevision

        // Playback starts (from detail 仍然播放 or double-click/Return) and succeeds while picture now succeeds.
        pictures.script(.picture(DriveFakePictures.picture(.driveFrame, seed: "ok")), for: identity)
        rig.state.playbackSucceeded(url: entry.url)

        #expect(pictures.readAgainCalls.contains([identity]), "successful playback must call readAgain for the file")
        #expect(rig.state.failedPictures == 0)
        #expect(rig.state.clearedNoDataRevision == revisionBefore + 1 && rig.state.clearedNoDataEntryID == entry.id)
        try await detailYieldUntil { rig.sleeper.requested.count >= 2 }
        rig.sleeper.release()
        try await detailYieldUntil {
            if case .picture = tile.state { return true }
            return false
        }
    }

    @Test func detailHidesNoDataNoticeWhenOpenFailureIsBodyFailureAndUnifiesWording() {
        // tog:N2: body failure ErrorCard and no-data notice are never shown together; all three texts share one verb.
        let bodyError = DriveFileBodyFailure(isQuarkFS: false).flayerError
        let otherError = FlayerError(category: .fileNotFound, message: "Missing", detail: "HTTP 404")
        #expect(DriveDetailScreen.showsNoDataNotice(driveNoData: true, openFailure: nil))
        #expect(DriveDetailScreen.showsNoDataNotice(driveNoData: true, openFailure: otherError))
        #expect(!DriveDetailScreen.showsNoDataNotice(driveNoData: true, openFailure: bodyError))
        #expect(!DriveDetailScreen.showsNoDataNotice(driveNoData: false, openFailure: nil))
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(DriveFileBodyFailure.title.contains("网盘没有送来") && DriveFileBodyFailure.title.contains("数据"))
            #expect(DriveDetailText.noDataNotice(driveName: "Home").contains("网盘没有送来") && DriveDetailText.noDataNotice(driveName: "Home").contains("数据"))
            #expect(FL("网盘没有送来数据").contains("网盘没有送来") && FL("网盘没有送来数据").contains("数据"))
            #expect(FL("网盘没有送来这个文件的数据，可能也无法播放").contains("网盘没有送来") && FL("网盘没有送来这个文件的数据，可能也无法播放").contains("数据"))
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(DriveFileBodyFailure.title.contains("didn't send") && DriveFileBodyFailure.title.contains("data"))
            #expect(DriveDetailText.noDataNotice(driveName: "Home").contains("didn't send") && DriveDetailText.noDataNotice(driveName: "Home").contains("data"))
            #expect(FL("网盘没有送来数据").contains("didn't send") && FL("网盘没有送来数据").contains("data"))
            #expect(FL("网盘没有送来这个文件的数据，可能也无法播放").contains("didn't send") && FL("网盘没有送来这个文件的数据，可能也无法播放").contains("data"))
        }
    }
}

@Suite struct DriveFrameReadingRowsTests {
    @Test func oneRowPerDriveRegisteredFirstThenSavedServers() {
        let saved = FlayerWebDAVServer(name: "Home", baseURL: URL(string: "https://dav.example.com/")!, userName: "")
        let rows = DriveFrameReadingRows.make(providers: [(id: "quarkfs", title: "QuarkFS"), (id: saved.driveID, title: "Home")], servers: [saved])
        #expect(rows.map(\.id) == ["quarkfs", saved.driveID], "each drive once")
        let fallback = DriveFrameReadingRows.make(providers: [], servers: [saved])
        #expect(fallback == [.init(id: saved.driveID, title: "Home")])
    }
}
