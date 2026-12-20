import Foundation
import SQLite3
import Testing
@testable import Flayer

// MARK: - Local test fakes

private final class Stub062Transport: ArtworkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [ArtworkHTTPRequest] = []
    private let handler: @Sendable (ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse

    init(handler: @escaping @Sendable (ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse) {
        self.handler = handler
    }

    var recordedRequests: [ArtworkHTTPRequest] {
        lock.withLock { requests }
    }

    var recordedPaths: [String] {
        lock.withLock { requests.map { $0.url.path } }
    }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        lock.withLock { requests.append(request) }
        return try await handler(request)
    }
}

private final class Concurrency062Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var peak = 0
    private var order: [String] = []

    func enter(_ label: String) -> Int {
        lock.withLock {
            active += 1
            if active > peak { peak = active }
            order.append(label)
            return active
        }
    }

    func leave() {
        lock.withLock { active -= 1 }
    }

    var maxActive: Int { lock.withLock { peak } }
    var startOrder: [String] { lock.withLock { order } }
}

/// The blocker owns the only API slot until the test observes every admission and promotion.
private struct LaneGate062: Sendable {
    enum Event: Equatable, Sendable { case occupied, queued(ArtworkRequestPriority), promoted }
    private let events = AsyncStream<Event>.makeStream()
    private let releaseBlocker = AsyncStream<Void>.makeStream()

    func observe(_ queue: ArtworkRequestQueue) async {
        let sink = events.continuation
        await queue.setAPIEnqueueHookForTesting { priority in sink.yield(.queued(priority)) }
    }

    func occupy() async {
        events.continuation.yield(.occupied)
        for await _ in releaseBlocker.stream {}
    }

    func didPromote() { events.continuation.yield(.promoted) }

    func wait(for expected: Event) async throws {
        // A missing event must fail, never unlock a successful phase on a timer.
        let timeout = DispatchWorkItem { [sink = events.continuation] in sink.finish() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel() }
        var iterator = events.stream.makeAsyncIterator()
        let observed = await iterator.next()
        try #require(observed == expected)
    }

    func release() {
        releaseBlocker.continuation.finish()
        events.continuation.finish()
    }
}

private struct Fake062Clock: ArtworkClock, @unchecked Sendable {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var current: Date
        var sleeps: [TimeInterval] = []
        init(_ date: Date) { self.current = date }
    }
    private let box: Box

    init(start: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        self.box = Box(start)
    }

    func now() -> Date { box.lock.withLock { box.current } }
    var recordedSleeps: [TimeInterval] { box.lock.withLock { box.sleeps } }

    func sleep(until date: Date) async throws {
        try Task.checkCancellation()
        box.lock.withLock {
            let delta = date.timeIntervalSince(box.current)
            if delta > 0 {
                box.sleeps.append(delta)
                box.current = date
            }
        }
        await Task.yield()
    }
}

private func jsonResponse062(_ object: Any, status: Int = 200) -> ArtworkHTTPResponse {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return ArtworkHTTPResponse(status: status, body: data)
}

private func makeTempDir062(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let fakeJPEG062 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0xFF, 0xD9])
private let fakeArt062 = NormalizedArtwork(data: fakeJPEG062, fileExtension: "jpg", width: 360, height: 540)

// MARK: - 0.6.2 Comprehensive Identification, Subfolder Units, Cache, Migration & UI Tests

@Suite("Flayer 0.6.2 folder context, subfolder units, cache, migration, and UI")
struct FolderContext062Tests {
    private static let epoch = Date(timeIntervalSince1970: 1_760_000_000)

    // MARK: 1. Parser table for every shape in 062-facts.md & edge cases (D1)

    @Test func parserTableCoversEveryFactsShapeAndEdgeCases() {
        struct Case {
            let parents: [String]
            let name: String
            let isFolder: Bool
            let expectedTitle: String
            let expectedYear: Int?
            let expectedSeason: Int?
            let expectedEpisode: Int?
            let expectedEpisodeTitle: String?
            let expectedKey: String
        }

        let cases: [Case] = [
            // Layout A — series folder with full-width year prefix and short-named subfolders
            Case(
                parents: ["动漫", "（2011）时轨之门", "S01"],
                name: "【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv",
                isFolder: false,
                expectedTitle: "时轨之门",
                expectedYear: 2011,
                expectedSeason: 1,
                expectedEpisode: 1,
                expectedEpisodeTitle: "开端",
                expectedKey: "时轨之门|2011"
            ),
            Case(
                parents: ["动漫", "（2011）时轨之门", " 0"],
                name: "【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv",
                isFolder: false,
                expectedTitle: "时轨之门 0",
                expectedYear: nil,
                expectedSeason: nil,
                expectedEpisode: 1,
                expectedEpisodeTitle: "零点的回响",
                expectedKey: "时轨之门0"
            ),
            Case(
                parents: ["动漫", "（2011）时轨之门", " 0"],
                name: "【02】【闭环曲线】【HEVC 3840×2160 FLAC】.mkv",
                isFolder: false,
                expectedTitle: "时轨之门 0",
                expectedYear: nil,
                expectedSeason: nil,
                expectedEpisode: 2,
                expectedEpisodeTitle: "闭环曲线",
                expectedKey: "时轨之门0"
            ),
            Case(
                parents: ["动漫", "（2011）时轨之门", "雾港的回声"],
                name: "01.mkv",
                isFolder: false,
                expectedTitle: "时轨之门 雾港的回声",
                expectedYear: nil,
                expectedSeason: nil,
                expectedEpisode: nil,
                expectedEpisodeTitle: nil,
                expectedKey: "时轨之门雾港的回声"
            ),
            Case(
                parents: ["动漫", "（2011）时轨之门", "静默星图的计算"],
                name: "01.mkv",
                isFolder: false,
                expectedTitle: "时轨之门 静默星图的计算",
                expectedYear: nil,
                expectedSeason: nil,
                expectedEpisode: nil,
                expectedEpisodeTitle: nil,
                expectedKey: "时轨之门静默星图的计算"
            ),
            Case(
                parents: ["动漫", "（2011）时轨之门"],
                name: "静默星图的计算",
                isFolder: true,
                expectedTitle: "时轨之门 静默星图的计算",
                expectedYear: nil,
                expectedSeason: nil,
                expectedEpisode: nil,
                expectedEpisodeTitle: nil,
                expectedKey: "时轨之门静默星图的计算"
            ),
            // Layout B — Chinese-numeral season folder + `S1 [NN]` with one-char typo in series folder
            Case(
                parents: ["动漫", "（2009）晴空物話", "第一季"],
                name: "Sky Tale S1 [01][Ma10p_2160p][x265_flac_ass].mkv",
                isFolder: false,
                expectedTitle: "晴空物話",
                expectedYear: 2009,
                expectedSeason: 1,
                expectedEpisode: 1,
                expectedEpisodeTitle: nil,
                expectedKey: "晴空物話|2009"
            ),
            Case(
                parents: ["动漫", "（2009）晴空物話", "第一季"],
                name: "Sky Tale S1 [09][Ma10p_2160p][x265_flac_ass].mkv",
                isFolder: false,
                expectedTitle: "晴空物話",
                expectedYear: 2009,
                expectedSeason: 1,
                expectedEpisode: 9,
                expectedEpisodeTitle: nil,
                expectedKey: "晴空物話|2009"
            ),
            Case(
                parents: ["动漫", "（2009）晴空物話", "第二季"],
                name: "Sky Tale S2 [01][Ma10p_2160p][x265_flac_ass].mkv",
                isFolder: false,
                expectedTitle: "晴空物話",
                expectedYear: 2009,
                expectedSeason: 2,
                expectedEpisode: 1,
                expectedEpisodeTitle: nil,
                expectedKey: "晴空物話|2009"
            ),
        ]

        for tc in cases {
            let parsed = MediaTitleParser.parse(name: tc.name, isFolder: tc.isFolder, parents: tc.parents)
            #expect(parsed.title == tc.expectedTitle)
            #expect(parsed.year == tc.expectedYear)
            #expect(parsed.season == tc.expectedSeason)
            #expect(parsed.episode == tc.expectedEpisode)
            #expect(parsed.episodeTitle == tc.expectedEpisodeTitle)
            #expect(parsed.titleKey == tc.expectedKey)
            if !tc.isFolder {
                let fullURL = URL(fileURLWithPath: "/Volumes/Drive/" + (tc.parents + [tc.name]).joined(separator: "/"))
                let fromURL = MediaTitleParser.parse(url: fullURL)
                #expect(fromURL.titleKey == tc.expectedKey)
                #expect(fromURL.season == tc.expectedSeason)
                #expect(fromURL.episode == tc.expectedEpisode)
            }
        }

        // Spacing variations of `S1 [NN]`
        for spacing in ["Sky Tale S1 [02][Ma10p_2160p].mkv", "Sky Tale S1[02][Ma10p_2160p].mkv", "Sky Tale S1  [02][Ma10p_2160p].mkv"] {
            let parsed = MediaTitleParser.parse(name: spacing)
            #expect(parsed.season == 1 && parsed.episode == 2)
        }

        // Chinese & Traditional numerals (valid 1...99, malformed rejected)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第一季") == 1)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第二季") == 2)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第十二季") == 12)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第 2 季") == 2)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第貳季") == 2)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第二十三季") == 23)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第十十季") == nil)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第百季") == nil)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "第100季") == nil)

        // Transparent quality folders skipped between series root and file
        let qualityWrapped = MediaTitleParser.parse(
            url: URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/S01/[HEVC 2160p FLAC]/Disc 1/05.mkv")
        )
        #expect(qualityWrapped.title == "时轨之门")
        #expect(qualityWrapped.year == 2011)
        #expect(qualityWrapped.season == 1)
        #expect(qualityWrapped.episode == 5)
        #expect(qualityWrapped.titleKey == "时轨之门|2011")

        // Stop folders never become titles (`Downloads`, `Desktop`, `动漫`, `下载`)
        let inDownloads = MediaTitleParser.parse(url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/01.mkv"))
        #expect(!inDownloads.title.lowercased().contains("download"))
        let inAnimeStop = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/NAS/动漫/星海彼岸 (2014).mkv"))
        #expect(inAnimeStop.title == "星海彼岸" && inAnimeStop.year == 2014)

        // Unverified outer folder (`周末看/星海彼岸/01.mkv`) does NOT prefix film title
        let weekendWatch = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/NAS/周末看/星海彼岸/01.mkv"))
        #expect(weekendWatch.title == "星海彼岸")
        #expect(weekendWatch.titleKey == "星海彼岸")
        #expect(weekendWatch.enclosingSeriesTitle == nil)

        // Collection folder with yearly subfolders (`科幻合集/星海彼岸 (2014)/01.mkv`) does NOT prefix collection name
        let collection = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/NAS/科幻合集/星海彼岸 (2014)/01.mkv"))
        #expect(collection.title == "星海彼岸")
        #expect(collection.year == 2014)
        #expect(collection.titleKey == "星海彼岸|2014")
    }

    // MARK: 2. One-key-for-all-callers test (D1.5)

    @Test func oneKeyForAllCallersAcrossLayoutAAndB() async throws {
        struct Sample {
            let parents: [String]
            let fileName: String
            let siblingName: String?
            let expectedKey: String
        }
        let samples: [Sample] = [
            Sample(parents: ["动漫", "（2011）时轨之门", "S01"], fileName: "【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv", siblingName: "【S01】【02】【遭遇】【HEVC 3840×2160 FLAC】.mkv", expectedKey: "时轨之门|2011"),
            Sample(parents: ["动漫", "（2011）时轨之门", " 0"], fileName: "【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv", siblingName: "【02】【闭环曲线】【HEVC 3840×2160 FLAC】.mkv", expectedKey: "时轨之门0"),
            Sample(parents: ["动漫", "（2011）时轨之门", "雾港的回声"], fileName: "01.mkv", siblingName: nil, expectedKey: "时轨之门雾港的回声"),
            Sample(parents: ["动漫", "（2011）时轨之门", "静默星图的计算"], fileName: "01.mkv", siblingName: nil, expectedKey: "时轨之门静默星图的计算"),
            Sample(parents: ["动漫", "（2009）晴空物話", "第一季"], fileName: "Sky Tale S1 [01][Ma10p_2160p][x265_flac_ass].mkv", siblingName: "Sky Tale S1 [02][Ma10p_2160p][x265_flac_ass].mkv", expectedKey: "晴空物話|2009"),
        ]

        let builder = HomeModelBuilder(fileExists: { _ in true })
        for (idx, sample) in samples.enumerated() {
            let fullPath = "/Volumes/Drive/" + (sample.parents + [sample.fileName]).joined(separator: "/")
            let fileURL = URL(fileURLWithPath: fullPath)
            let direct = MediaTitleParser.parse(url: fileURL)

            // 1. HomeModelBuilder
            let row = HomeMediaRow(
                mediaID: Int64(idx + 1),
                url: fileURL,
                libraryTitle: sample.fileName,
                duration: 1440,
                lastPlayed: Self.epoch
            )
            let homeModel = builder.build(rows: [row])
            let homeKey = try #require(homeModel.allTitles.first?.key)

            // 2. ArtworkIdentifier
            let prepared = try #require(await ArtworkIdentifier.prepare(items: [ArtworkItem(mediaID: Int64(idx + 1), url: fileURL, libraryTitle: sample.fileName)]))

            // 3. DriveTitleDetailSource (real folder listing with sibling episode when in a series folder)
            let entry = NetworkShareEntry(url: fileURL, name: sample.fileName, kind: .media, size: 1024, modified: Self.epoch)
            var folderEntries = [entry]
            if let sib = sample.siblingName {
                let sibURL = URL(fileURLWithPath: "/Volumes/Drive/" + (sample.parents + [sib]).joined(separator: "/"))
                folderEntries.append(NetworkShareEntry(url: sibURL, name: sib, kind: .media, size: 1024, modified: Self.epoch))
            }
            let detailOut = try #require(DriveTitleDetailSource.make(DriveTitleDetailSource.Input(
                driveName: "TestDrive",
                folderNames: sample.parents,
                entries: folderEntries,
                clicked: entry,
                stableURL: { $0.url },
                watch: { _ in nil }
            )))

            // 4. DriveLookupQuery (from parser)
            let lookupKind: DriveLookupKind = detailOut.local.kind == TitleDetailKind.series ? .series : .film
            let lookupQuery = try #require(DriveLookupQuery(parsed: direct, kind: lookupKind))

            #expect(direct.titleKey == sample.expectedKey)
            #expect(homeKey == sample.expectedKey)
            #expect(prepared.key == sample.expectedKey)
            #expect(detailOut.local.titleKey == sample.expectedKey)
            #expect(detailOut.query?.titleKey == sample.expectedKey)
            #expect(lookupQuery.titleKey == sample.expectedKey)
        }
    }

    // MARK: 3. Subfolder unit discovery, classification, and 5-tier resolution (D2)

    @Test func unitDiscoveryClassificationAndFiveTierResolution() async throws {
        let tempRoot = try makeTempDir062("flayer-units-062")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let seriesRoot = tempRoot.appendingPathComponent("动漫/（2011）时轨之门", isDirectory: true)
        let s01Dir = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let zeroDir = seriesRoot.appendingPathComponent(" 0", isDirectory: true)
        let fogDir = seriesRoot.appendingPathComponent("雾港的回声", isDirectory: true)
        let webDir = seriesRoot.appendingPathComponent("静默星图的计算", isDirectory: true)
        let arcDir = seriesRoot.appendingPathComponent("暗影篇", isDirectory: true)
        let ambigA = seriesRoot.appendingPathComponent("外传甲", isDirectory: true)
        let ambigB = seriesRoot.appendingPathComponent("外传乙", isDirectory: true)
        for d in [s01Dir, zeroDir, fogDir, webDir, arcDir, ambigA, ambigB] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        var s01Files: [TitleDetailFile] = []
        for n in 1...4 {
            let url = s01Dir.appendingPathComponent("【S01】【\(String(format: "%02d", n))】【集\(n)】【HEVC 3840×2160 FLAC】.mkv")
            FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
            s01Files.append(TitleDetailFile(id: Int64(n), url: url, title: url.lastPathComponent, season: 1, episode: n, duration: 1440))
        }
        for n in 1...4 {
            let url = zeroDir.appendingPathComponent("【\(String(format: "%02d", n))】【零点的回响\(n)】【HEVC 3840×2160 FLAC】.mkv")
            FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
        }
        let fogFile = fogDir.appendingPathComponent("01.mkv")
        FileManager.default.createFile(atPath: fogFile.path, contents: Data(repeating: 0, count: 4096))
        for n in 1...4 {
            let url = webDir.appendingPathComponent("0\(n).mkv")
            FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
        }
        for n in 1...4 {
            let url = arcDir.appendingPathComponent("【\(String(format: "%02d", n))】【暗影\(n)】.mkv")
            FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
        }
        for dir in [ambigA, ambigB] {
            for n in 1...4 {
                let url = dir.appendingPathComponent("【\(String(format: "%02d", n))】【外传\(n)】.mkv")
                FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
            }
        }

        let discoverer = TitleDetailFolderDiscoverer(cacheLifetime: 0)
        let discovery = await discoverer.discoverAll(existingFiles: s01Files, keys: ["时轨之门|2011"], isSeries: true)
        let byFolder = Dictionary(uniqueKeysWithValues: discovery.units.map { ($0.folderName, $0) })

        // Verify classification (D2.2)
        let zeroUnit = try #require(byFolder["0"])
        #expect(zeroUnit.classification == .episodeLike)
        #expect(zeroUnit.isWeakUnit == true)
        #expect(zeroUnit.compositeTitle == "时轨之门 0")
        #expect(zeroUnit.compositeKey == "时轨之门0")
        #expect(zeroUnit.files.count == 4)

        let fogUnit = try #require(byFolder["雾港的回声"])
        #expect(fogUnit.classification == .filmLike)
        #expect(fogUnit.compositeTitle == "时轨之门 雾港的回声")

        let webUnit = try #require(byFolder["静默星图的计算"])
        #expect(webUnit.classification == .filmLike)
        #expect(webUnit.files.count == 4)

        let arcUnit = try #require(byFolder["暗影篇"])
        #expect(arcUnit.classification == .episodeLike)

        // Verify offline Tiers 1–3 (ZERO network requests)
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "时轨之门|2011",
            folderTitle: "时轨之门",
            folderYear: 2011,
            tmdbTitle: "时轨之门",
            tmdbOriginalTitle: "Chrono Gate",
            tmdbYear: 2011,
            tmdbSeasons: [
                TMDBSeasonSummary(seasonNumber: 1, name: "第一季", overview: nil, airDate: "2011-04-06", episodeCount: 24, poster: nil),
                TMDBSeasonSummary(seasonNumber: 2, name: "暗影篇", overview: nil, airDate: "2012-04-06", episodeCount: 12, poster: nil),
            ]
        )
        let movieCandidates: [TMDBMovieCandidate] = [
            TMDBMovieCandidate(id: "7001", title: "时轨之门：雾港的回声", overview: "Movie overview", releaseDate: "2013-04-20"),
            TMDBMovieCandidate(id: "7002", title: "时轨之门23β：边界上的回响", overview: "OVA", releaseDate: "2015-12-02"),
        ]

        let offline = SeriesUnitResolver.resolveOffline(
            units: discovery.units,
            anchor: anchor,
            placementsByPath: [:],
            artworkRecords: [:],
            onlineMatchCache: [:],
            movieCandidates: movieCandidates,
            movieDetails: [:],
            season0Episodes: [],
            seriesMedianEpisodeSeconds: 1440
        )

        if case .filmMovie(_, let id, let title, _, _, _, _, _) = offline.resolved[fogUnit.key] {
            #expect(id == "7001")
            #expect(title == "时轨之门：雾港的回声")
        } else {
            Issue.record("Expected 雾港的回声 to resolve in Tier 3a")
        }
        #expect(offline.resolved[arcUnit.key] == .anchorSeason(2))
        #expect(offline.needsCompositeSearch.contains(where: { $0.key == zeroUnit.key }))
        #expect(offline.needsCompositeSearch.contains(where: { $0.key == webUnit.key }))

        // Tier 4 online composite search: resolves ` 0/` to TV `时轨之门 0`, `静默星图的计算/` to filmTV,
        // and leaves ambiguous pair (`外传甲` + `外传乙` competing for same TMDB ID) unmatched!
        let transport = Stub062Transport { req in
            let comps = URLComponents(url: req.url, resolvingAgainstBaseURL: false)
            let q = comps?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if req.url.path == "/3/search/tv" && q == "时轨之门 0" {
                return jsonResponse062(["results": [
                    ["id": 9101, "name": "时轨之门", "first_air_date": "2011-04-06"],
                    ["id": 9102, "name": "时轨之门 0", "first_air_date": "2018-04-12", "poster_path": "/rel0.jpg"],
                ]])
            }
            if req.url.path == "/3/search/movie" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": []])
            }
            if req.url.path == "/3/search/tv" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": [
                    ["id": 9105, "name": "时轨之门：静默星图的计算", "first_air_date": "2014-10-14", "poster_path": "/web.jpg"],
                ]])
            }
            if req.url.path == "/3/search/tv" && (q.contains("外传甲") || q.contains("外传乙")) {
                return jsonResponse062(["results": [
                    ["id": 9999, "name": "时轨之门 外传甲 外传乙", "first_air_date": "2019-01-01"],
                ]])
            }
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock()
        let queue = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: 0)
        let tmdb = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-tmdb-key-062"), origin: .saved),
            queue: queue,
            clock: clock,
            userAgent: "FlayerTests/1.0"
        )
        let ambigAUnit = try #require(byFolder["外传甲"])
        let ambigBUnit = try #require(byFolder["外传乙"])
        var offlineForOnline = offline
        offlineForOnline.needsCompositeSearch = [zeroUnit, webUnit, ambigAUnit, ambigBUnit]
        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdb,
            bangumi: nil,
            store: nil,
            language: "zh-Hans",
            generation: 0,
            persistHistory: false,
            isAllowed: { true }
        )
        let onlineOut = await SeriesUnitResolver.resolveOnline(
            offline: offlineForOnline,
            anchor: anchor,
            fetchers: fetchers
        )
        let online = onlineOut.resolved

        if case .relatedTV(_, let id, let title, let year, _, _, _, _) = online[zeroUnit.key] {
            #expect(id == "9102")
            #expect(title == "时轨之门 0")
            #expect(year == 2018)
        } else {
            Issue.record("Expected 0/ to resolve to relatedTV 9102")
        }
        if case .filmTV(_, let id, let title, let year, _, _, _, _) = online[webUnit.key] {
            #expect(id == "9105")
            #expect(title == "时轨之门：静默星图的计算")
            #expect(year == 2014)
        } else {
            Issue.record("Expected 静默星图的计算/ to resolve to filmTV 9105")
        }
        #expect(online[ambigAUnit.key] == .unmatched)
        #expect(online[ambigBUnit.key] == .unmatched)
    }

    // MARK: 4. Composite acceptance rule & bare number never sent (D2.4, D5.1)

    @Test func compositeAcceptanceRuleAndBareNumberNeverSent() {
        #expect(!CompositeTitleRule.accepts(
            anchorTitles: ["时轨之门"], anchorYear: 2011, unitTitle: "0",
            candidateNames: ["时轨之门"], candidateYear: 2011
        ))
        #expect(CompositeTitleRule.accepts(
            anchorTitles: ["时轨之门"], anchorYear: 2011, unitTitle: "0",
            candidateNames: ["时轨之门 0"], candidateYear: 2018
        ))
        #expect(!CompositeTitleRule.accepts(
            anchorTitles: ["时轨之门"], anchorYear: 2011, unitTitle: "零点的回响",
            candidateNames: ["时轨之门23β：边界上的回响"], candidateYear: 2015
        ))
        #expect(CompositeTitleRule.accepts(
            anchorTitles: ["时轨之门"], anchorYear: 2011, unitTitle: "雾港的回声",
            candidateNames: ["时轨之门：雾港的回声"], candidateYear: 2013
        ))
        #expect(!CompositeTitleRule.accepts(
            anchorTitles: ["时轨之门"], anchorYear: 2011, unitTitle: "雾港的回声",
            candidateNames: ["时轨之门：雾港的回声"], candidateYear: 2005
        ))

        let query = ArtworkQuery(
            title: "时轨之门 0",
            year: nil,
            kind: .series,
            composite: CompositeTitleContext(anchorTitles: ["时轨之门"], anchorYear: 2011, unitTitle: "0")
        )
        let anchorOnly = ArtworkCandidate(providerID: "9101", names: ["时轨之门"], year: 2011, imageText: nil, kindMatches: true, isSeries: true)
        #expect(ArtworkTitleMatcher.best(for: query, among: [anchorOnly]) == nil)
        let sequel = ArtworkCandidate(providerID: "9102", names: ["时轨之门 0"], year: 2018, imageText: nil, kindMatches: true, isSeries: true)
        #expect(ArtworkTitleMatcher.best(for: query, among: [anchorOnly, sequel])?.candidate.providerID == "9102")

        #expect(!PreparedTitle.looksLikeATitle("01"))
        #expect(!PreparedTitle.looksLikeATitle("001"))
        let bareParsed = MediaTitleParser.parse(url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/01.mkv"))
        #expect(DriveLookupQuery(parsed: bareParsed, kind: .film) == nil)

        let fogParsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/雾港的回声/01.mkv"))
        let fogQuery = DriveLookupQuery(parsed: fogParsed, kind: .film)
        #expect(fogQuery?.title == "时轨之门 雾港的回声")
        #expect(fogQuery?.composite?.anchorTitles == ["时轨之门"])
        #expect(fogQuery?.composite?.unitTitle == "雾港的回声")
    }

    // MARK: 5. TV match never becomes a film & length tier vetoes (D3)

    @Test func tvMatchNeverBecomesFilmAndLengthTierVetoes() {
        let epURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/ 0/【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv")
        let s1URL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/S01/【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv")

        // D3.1: Locked AND automatic TV matches never become .film in HomeModelBuilder
        for locked in [true, false] {
            let ident = HomeIdentity(
                title: "零点的回响",
                kind: .movie,
                guess: .anime,
                seriesKey: "零点的回响",
                userLocked: locked,
                matchedTitle: "时轨之门 0",
                matchedYear: 2018,
                artworkSource: .online,
                provider: "tmdb",
                providerID: "9102",
                contentFacts: PosterContentFacts(media: .tv, genreIDs: [16])
            )
            let row = HomeMediaRow(
                mediaID: 1, url: epURL, libraryTitle: epURL.lastPathComponent,
                duration: 1440, lastPlayed: Self.epoch, resumePosition: 300,
                watched: false, identity: ident
            )
            let home = HomeModelBuilder(fileExists: { _ in true }).build(rows: [row])
            let tile = home.allTitles.first
            #expect(tile?.kind == HomeTitleKind.series)
            #expect(tile?.memberFilms.isEmpty == true)
        }

        // D3.2: Guard 6b rejects TV matches from folding as member films of parent series
        let seriesIdent = HomeIdentity(
            title: "时轨之门", year: 2011, season: 1, episode: 1,
            kind: .episode, guess: .anime, seriesKey: "时轨之门|2011",
            matchedTitle: "时轨之门", matchedYear: 2011,
            artworkSource: .online, provider: "tmdb", providerID: "9101",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16])
        )
        let seriesRow = HomeMediaRow(
            mediaID: 2, url: s1URL, libraryTitle: s1URL.lastPathComponent,
            duration: 1440, lastPlayed: Self.epoch, watched: true, identity: seriesIdent
        )
        let lockedZeroIdent = HomeIdentity(
            title: "时轨之门 0", episode: 1,
            kind: .episode, guess: .anime, seriesKey: "时轨之门0",
            userLocked: true, matchedTitle: "时轨之门 0", matchedYear: 2018,
            artworkSource: .online, provider: "tmdb", providerID: "9102",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16])
        )
        let lockedTVZeroRow = HomeMediaRow(
            mediaID: 3, url: epURL, libraryTitle: epURL.lastPathComponent,
            duration: 1440, lastPlayed: Self.epoch.addingTimeInterval(60), resumePosition: 100,
            watched: false, identity: lockedZeroIdent
        )
        let built = HomeModelBuilder(fileExists: { _ in true }).build(rows: [lockedTVZeroRow, seriesRow])
        #expect(built.title(forKey: "时轨之门|2011")?.memberFilms.isEmpty == true)
        #expect(built.title(forKey: "时轨之门0")?.kind == HomeTitleKind.series)

        // D3.4: Length tier vetoes
        let ova24 = TMDBMovieCandidate(id: "7002", title: "时轨之门23β：边界上的回响", overview: "OVA", releaseDate: "2015-12-02")
        var ovaDetails = TMDBTitleDetails()
        ovaDetails.title = ova24.title
        ovaDetails.runtimeMinutes = 24
        ovaDetails.releaseDate = "2015-12-02"

        let zeroFile = TitleDetailFile(
            id: 10, url: epURL, title: epURL.lastPathComponent,
            season: nil, episode: 1, episodeTitle: "零点的回响",
            duration: 24 * 60
        )
        let candidateFilm = TitleDetailMemberFilm(
            id: "zero-ep1", file: zeroFile,
            descriptor: SeriesFilmRules.parseFilmDescriptor(from: epURL, seriesTitles: ["时轨之门"])
        )
        let zeroDirKey = SeriesFilmRules.directoryKey(for: epURL.deletingLastPathComponent())

        let m1 = SeriesFilmMatcher.matchFilms(
            films: [candidateFilm],
            candidates: [ova24],
            candidateDetails: ["7002": ovaDetails],
            seriesTitles: ["时轨之门"],
            seriesYear: 2011,
            medianEpisodeSeconds: 24 * 60,
            episodeLikeUnitDirectories: [zeroDirKey],
            allowLengthTier: true
        )
        #expect(m1.isEmpty)

        let m2 = SeriesFilmMatcher.matchFilms(
            films: [candidateFilm],
            candidates: [ova24],
            candidateDetails: ["7002": ovaDetails],
            seriesTitles: ["时轨之门"],
            seriesYear: 2011,
            medianEpisodeSeconds: 24 * 60,
            episodeLikeUnitDirectories: [],
            allowLengthTier: true
        )
        #expect(m2.isEmpty)

        let lockedTVFilm = TitleDetailMemberFilm(
            id: "web-tv",
            file: TitleDetailFile(id: 11, url: URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/静默星图的计算/01.mkv"), title: "01.mkv", duration: 90 * 60),
            lockedTMDBTVSeriesID: "9105",
            matchedTitle: "时轨之门：静默星图的计算",
            descriptor: .init(subtitle: "静默星图的计算")
        )
        var fogDetails = TMDBTitleDetails()
        fogDetails.title = "时轨之门：雾港的回声"
        fogDetails.runtimeMinutes = 90
        let fogCand = TMDBMovieCandidate(id: "7001", title: "时轨之门：雾港的回声", releaseDate: "2013-04-20")
        let m3 = SeriesFilmMatcher.matchFilms(
            films: [lockedTVFilm],
            candidates: [fogCand],
            candidateDetails: ["7001": fogDetails],
            seriesTitles: ["时轨之门"],
            seriesYear: 2011,
            medianEpisodeSeconds: 24 * 60,
            allowLengthTier: true
        )
        #expect(m3.isEmpty)
    }

    // MARK: 6. Episode ordering independent of listing order and grid sort (D4)

    @Test func episodeOrderingIndependentOfListingAndGridSort() throws {
        let shuffledNumbers = [9, 19, 21, 22, 1, 3, 12, 2, 10, 4]
        let parents = ["动漫", "（2009）晴空物話", "第一季"]

        let entries: [NetworkShareEntry] = shuffledNumbers.enumerated().map { idx, n in
            let name = String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n)
            let url = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2009）晴空物話/第一季/\(name)")
            return NetworkShareEntry(
                url: url,
                name: name,
                kind: .media,
                size: Int64(10_000_000 - idx * 500_000),
                modified: Self.epoch.addingTimeInterval(Double((25 - n) * 60))
            )
        }

        let byName = DriveBrowserOrdering.visible(
            entries,
            sort: DriveBrowserSort(field: .name, ascending: true),
            filter: "",
            showsSubtitles: false,
            parents: parents
        )
        let gridEpisodes = byName.compactMap { MediaTitleParser.parse(name: $0.name, isFolder: false, parents: parents).episode }
        #expect(gridEpisodes == shuffledNumbers.sorted())

        let bySize = DriveBrowserOrdering.visible(
            entries,
            sort: DriveBrowserSort(field: .size, ascending: true),
            filter: "",
            showsSubtitles: false,
            parents: parents
        )
        let sizeEpisodes = bySize.compactMap { MediaTitleParser.parse(name: $0.name, isFolder: false, parents: parents).episode }
        #expect(sizeEpisodes != shuffledNumbers.sorted())

        let detailFromShuffled = try #require(DriveTitleDetailSource.make(DriveTitleDetailSource.Input(
            driveName: "TestDrive",
            folderNames: parents,
            entries: bySize,
            clicked: bySize[0],
            stableURL: { $0.url },
            watch: { _ in nil }
        )))
        let detailEpisodes = detailFromShuffled.local.seasons.first?.episodes.compactMap(\.episode) ?? []
        #expect(detailEpisodes == shuffledNumbers.sorted())

        let homeFiles = entries.enumerated().map { idx, e -> TitleDetailFile in
            let p = MediaTitleParser.parse(url: e.url)
            return TitleDetailFile(id: Int64(idx + 1), url: e.url, title: e.name, season: p.season, episode: p.episode, duration: 1440)
        }
        let homeLocal = TitleDetailLocal(titleKey: "晴空物話|2009", displayTitle: "晴空物話", year: 2009, kind: .series, files: homeFiles)
        let homeEpisodes = homeLocal.seasons.first(where: { $0.id == .numbered(1) })?.episodes.compactMap(\.episode) ?? []
        #expect(homeEpisodes == shuffledNumbers.sorted())
    }

    // MARK: 7. Shared online_match_cache, coalescing, priority lanes, image pool, config persistence (D5)

    @Test @MainActor func sharedOnlineMatchCacheCoalescingAndQueueLanes() async throws {
        let dir = try makeTempDir062("flayer-cache-062")
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let now = Date()

        // Drive writes online_match_cache -> Home reuses it with ZERO /search requests!
        let rec = OnlineMatchCacheRecord(
            titleKey: "时轨之门|2011",
            kind: "series",
            provider: "tmdb",
            providerID: "9101",
            matchedTitle: "时轨之门",
            matchedYear: 2011,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            posterPath: "/gate-poster.jpg",
            backdropPath: "/gate-bg.jpg",
            overview: "Overview",
            originalLanguage: "ja",
            isMiss: false,
            fetchedAt: now,
            expiresAt: now.addingTimeInterval(7 * 86_400)
        )
        try store.saveOnlineMatch(rec, ifGeneration: store.currentGeneration)
        #expect(store.onlineMatch(forKey: "时轨之门|2011", kind: "series")?.providerID == "9101")

        let transport = Stub062Transport { req in
            if req.url.path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500", "original"]]])
            }
            if req.url.host == "image.tmdb.org" {
                return ArtworkHTTPResponse(status: 200, body: fakeJPEG062)
            }
            Issue.record("Unexpected API search request when online_match_cache hit: \(req.url.absoluteString)")
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock(start: now)
        let queue = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: 0)
        let tmdb = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-tmdb-key-062"), origin: .saved),
            queue: queue,
            clock: clock,
            userAgent: "FlayerTests/1.0"
        )
        tmdb.attachConfigStore(store, canWrite: { true })

        let poster = try await tmdb.poster(forCachedMatch: rec)
        #expect(poster?.data == fakeJPEG062)
        let pathsAfterFirst = transport.recordedPaths
        #expect(!pathsAfterFirst.contains(where: { $0.contains("/search/") }))
        #expect(pathsAfterFirst.filter { $0 == "/3/configuration" }.isEmpty, "Cached-match poster download skips both /search and /configuration")

        // D5.5: Fresh TMDBClient fetches /3/configuration once during search and persists it for 30 days;
        // a second fresh TMDBClient reuses the persisted config with ZERO /3/configuration requests!
        let cfgTransport = Stub062Transport { req in
            if req.url.path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500", "original"]]])
            }
            if req.url.path == "/3/search/tv" {
                return jsonResponse062(["results": [["id": 9101, "name": "时轨之门", "first_air_date": "2011-04-06", "poster_path": "/gate-poster.jpg"]]])
            }
            return jsonResponse062(["results": []])
        }
        let cfgQueue = ArtworkRequestQueue(transport: cfgTransport, clock: clock, minimumInterval: 0)
        let cfgClient1 = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-tmdb-key-062"), origin: .saved),
            queue: cfgQueue,
            clock: clock,
            userAgent: "FlayerTests/1.0"
        )
        cfgClient1.attachConfigStore(store, canWrite: { true })
        let m1 = try await cfgClient1.match(for: ArtworkQuery(title: "时轨之门", year: 2011, kind: .series))
        #expect(m1?.providerID == "9101")
        #expect(cfgTransport.recordedPaths.filter { $0 == "/3/configuration" }.count == 1)

        let cfgClient2 = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-tmdb-key-062"), origin: .saved),
            queue: cfgQueue,
            clock: clock,
            userAgent: "FlayerTests/1.0"
        )
        cfgClient2.attachConfigStore(store, canWrite: { true })
        let m2 = try await cfgClient2.match(for: ArtworkQuery(title: "时轨之门", year: 2011, kind: .series))
        #expect(m2?.providerID == "9101")
        #expect(cfgTransport.recordedPaths.filter { $0 == "/3/configuration" }.count == 1, "Second TMDBClient must reuse 30-day persisted config")

        // D5.2: clearAutomatic clears online_match_cache
        try store.clearAutomatic()
        #expect(store.onlineMatch(forKey: "时轨之门|2011", kind: "series") == nil)

        // D5.3: In-flight coalescing — 4 concurrent identical match() calls fire only 1 HTTP search
        let coalesceTransport = Stub062Transport { req in
            try await Task.sleep(for: .milliseconds(30))
            if req.url.path == "/3/search/tv" {
                return jsonResponse062(["results": [["id": 9101, "name": "时轨之门", "first_air_date": "2011-04-06", "poster_path": "/p.jpg"]]])
            }
            return jsonResponse062(["results": []])
        }
        let coalesceQueue = ArtworkRequestQueue(transport: coalesceTransport, clock: clock, minimumInterval: 0)
        let coalesceTMDB = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-tmdb-key-062"), origin: .saved),
            queue: coalesceQueue,
            clock: clock,
            userAgent: "FlayerTests/1.0"
        )
        let q = ArtworkQuery(title: "时轨之门", year: 2011, kind: .series)
        let results = try await withThrowingTaskGroup(of: ArtworkMatch?.self) { group in
            for _ in 0..<4 {
                group.addTask { try await coalesceTMDB.match(for: q) }
            }
            var out: [ArtworkMatch?] = []
            for try await m in group { out.append(m) }
            return out
        }
        #expect(results.count == 4 && results.allSatisfy { $0?.providerID == "9101" })
        #expect(coalesceTransport.recordedPaths.filter { $0 == "/3/search/tv" }.count == 1)

        // D5.4: Queue spacing (TMDB 0.1 s vs Bangumi 0.5 s) + image pool up to 6 concurrent without API spacing
        let spacingClock = Fake062Clock(start: now)
        let spacingTransport = Stub062Transport { _ in jsonResponse062([:]) }
        let spacingQueue = ArtworkRequestQueue(transport: spacingTransport, clock: spacingClock)
        _ = try await spacingQueue.send(ArtworkHTTPRequest(service: .tmdb, url: URL(string: "https://api.themoviedb.org/3/tv/1")!))
        _ = try await spacingQueue.send(ArtworkHTTPRequest(service: .tmdb, url: URL(string: "https://api.themoviedb.org/3/tv/2")!))
        _ = try await spacingQueue.send(ArtworkHTTPRequest(service: .bangumi, url: URL(string: "https://api.bgm.tv/v0/subjects/1")!))
        _ = try await spacingQueue.send(ArtworkHTTPRequest(service: .bangumi, url: URL(string: "https://api.bgm.tv/v0/subjects/2")!))
        #expect(spacingClock.recordedSleeps.contains(where: { abs($0 - 0.1) < 0.001 }))
        #expect(spacingClock.recordedSleeps.contains(where: { abs($0 - 0.5) < 0.001 }))

        let imgCounter = Concurrency062Counter()
        let imgClock = Fake062Clock(start: now)
        let imgTransport = Stub062Transport { req in
            _ = imgCounter.enter(req.url.lastPathComponent)
            try await Task.sleep(for: .milliseconds(40))
            imgCounter.leave()
            return ArtworkHTTPResponse(status: 200, body: fakeJPEG062)
        }
        let imgQueue = ArtworkRequestQueue(transport: imgTransport, clock: imgClock)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 1...6 {
                group.addTask {
                    _ = try await imgQueue.send(ArtworkHTTPRequest(
                        service: .tmdb,
                        url: URL(string: "https://image.tmdb.org/t/p/w500/p\(i).jpg")!,
                        isImage: true
                    ))
                }
            }
            try await group.waitForAll()
        }
        #expect(imgCounter.maxActive == 6)
        #expect(imgClock.recordedSleeps.isEmpty)

        // Priority lanes: `.interactive` beats queued `.background` waiters
        let laneCounter = Concurrency062Counter()
        let gate = LaneGate062()
        defer { gate.release() }
        let laneTransport = Stub062Transport { req in
            _ = laneCounter.enter(req.url.lastPathComponent)
            if req.url.lastPathComponent == "first" { await gate.occupy() }
            laneCounter.leave()
            return jsonResponse062([:])
        }
        let laneQueue = ArtworkRequestQueue(transport: laneTransport, clock: Fake062Clock(start: now), minimumInterval: 0, maximumInFlight: 1)
        await gate.observe(laneQueue)
        let t1 = Task { try await laneQueue.send(ArtworkHTTPRequest(service: .tmdb, url: URL(string: "https://api.themoviedb.org/3/first")!, priority: .background)) }
        try await gate.wait(for: .occupied)
        let t2 = Task { try await laneQueue.send(ArtworkHTTPRequest(service: .tmdb, url: URL(string: "https://api.themoviedb.org/3/bg_waiter")!, priority: .background)) }
        try await gate.wait(for: .queued(.background))
        let t3 = Task { try await laneQueue.send(ArtworkHTTPRequest(service: .tmdb, url: URL(string: "https://api.themoviedb.org/3/interactive_urgent")!, priority: .interactive)) }
        try await gate.wait(for: .queued(.interactive))
        gate.release()
        _ = try await (t1.value, t2.value, t3.value)
        #expect(laneCounter.startOrder == ["first", "interactive_urgent", "bg_waiter"])
    }

    // MARK: 8. Locked Home match reused by Drive browser with zero searches & history-off writes nothing (D5.2)

    @Test @MainActor func lockedHomeMatchReusedByDriveLookupAndHistoryOffWritesNothing() async throws {
        let dir = try makeTempDir062("flayer-drive-home-062")
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        try store.lockMatch(
            key: "晴空物話|2009",
            provider: "tmdb",
            providerID: "8801",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "晴空物语",
            matchedYear: 2009
        )
        _ = try store.store(
            fakeArt062,
            key: "晴空物話|2009",
            source: .online,
            provider: "tmdb",
            providerID: "8801",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "晴空物语",
            matchedYear: 2009
        )

        let transport = Stub062Transport { req in
            Issue.record("No search should fire when locked Home artwork exists: \(req.url.absoluteString)")
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock(start: Self.epoch)
        let online = OnlineArtworkService(
            transport: transport,
            clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true },
            isolated: false,
            minimumInterval: 0
        )
        let onPolicy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(
            online: online,
            artworkStore: store,
            language: { "zh-Hans" },
            clock: { Self.epoch },
            policyProvider: { onPolicy }
        )
        let parsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Drive/动漫/（2009）晴空物話/第一季/Sky Tale S1 [01].mkv"))
        let query = try #require(DriveLookupQuery(parsed: parsed, kind: .series))
        let outcome = await lookup.lookup(query, policy: onPolicy, includeDetails: false)
        if case .matched(let match) = outcome {
            #expect(match.provider == "tmdb")
            #expect(match.providerID == "8801")
            #expect(match.title == "晴空物语")
        } else {
            Issue.record("Expected drive lookup to reuse locked Home match")
        }
        #expect(transport.recordedPaths.isEmpty)

        // History off returns `.notAllowed` and writes nothing to online_match_cache
        let offPolicy = DrivePicturePolicy(persistHistory: false, onlineMatching: true, onlineNoticeAcknowledged: true)
        let offLookup = LiveDriveOnlineLookup(
            online: online,
            artworkStore: store,
            language: { "zh-Hans" },
            clock: { Self.epoch },
            policyProvider: { offPolicy }
        )
        let otherParsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/S01/E01.mkv"))
        let otherQuery = try #require(DriveLookupQuery(parsed: otherParsed, kind: .series))
        let offOutcome = await offLookup.lookup(otherQuery, policy: offPolicy, includeDetails: false)
        #expect(offOutcome == .notAllowed)
        #expect(store.onlineMatch(forKey: otherQuery.titleKey, kind: "series") == nil)
    }

    // MARK: 9. Layout A cold series-page TMDB request count test (D2 + D5)

    @Test @MainActor func layoutAColdSeriesPageRequestCountBounded() async throws {
        let dir = try makeTempDir062("flayer-layout-a-062")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seriesRoot = dir.appendingPathComponent("动漫/（2011）时轨之门", isDirectory: true)
        let s01Dir = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let zeroDir = seriesRoot.appendingPathComponent(" 0", isDirectory: true)
        let fogDir = seriesRoot.appendingPathComponent("雾港的回声", isDirectory: true)
        let webDir = seriesRoot.appendingPathComponent("静默星图的计算", isDirectory: true)
        for d in [s01Dir, zeroDir, fogDir, webDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let s01Ep1 = s01Dir.appendingPathComponent("【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv")
        let s01Ep2 = s01Dir.appendingPathComponent("【S01】【02】【遭遇】【HEVC 3840×2160 FLAC】.mkv")
        FileManager.default.createFile(atPath: s01Ep1.path, contents: Data(repeating: 0, count: 1024))
        FileManager.default.createFile(atPath: s01Ep2.path, contents: Data(repeating: 0, count: 1024))
        for n in 1...4 {
            let url = zeroDir.appendingPathComponent("【\(String(format: "%02d", n))】【零点的回响\(n)】【HEVC 3840×2160 FLAC】.mkv")
            FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
        }
        let fogFile = fogDir.appendingPathComponent("01.mkv")
        FileManager.default.createFile(atPath: fogFile.path, contents: Data(repeating: 0, count: 4096))
        for n in 1...4 {
            let url = webDir.appendingPathComponent("0\(n).mkv")
            FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 0, count: 1024))
        }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let artworkStore = try #require(library.artworkStore)
        artworkStore.saveTMDBImageConfig(base: "https://image.tmdb.org/t/p/", size: "w500")
        _ = try artworkStore.store(
            fakeArt062,
            key: "时轨之门|2011",
            source: .online,
            provider: "tmdb",
            providerID: "9101",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "时轨之门",
            matchedYear: 2011
        )

        let src1 = MediaSource(url: s01Ep1, kind: .file, title: s01Ep1.lastPathComponent)
        let src2 = MediaSource(url: s01Ep2, kind: .file, title: s01Ep2.lastPathComponent)
        _ = library.setWatched([src1], watched: true, persistHistory: true)
        _ = library.setWatched([src2], watched: false, persistHistory: true)
        library.saveResumePosition(source: src1, seconds: 0, duration: 1440)
        library.saveResumePosition(source: src2, seconds: 300, duration: 1440)
        let id1 = try #require(library.item(for: s01Ep1)?.id)
        let id2 = try #require(library.item(for: s01Ep2)?.id)
        try artworkStore.saveIdentity(MediaIdentityRecord(mediaID: id1, parsed: MediaTitleParser.parse(url: s01Ep1)))
        try artworkStore.saveIdentity(MediaIdentityRecord(mediaID: id2, parsed: MediaTitleParser.parse(url: s01Ep2)))

        let validPNG = DriveFakePictures.block(seed: "star-poster", width: 300, height: 450)
        let transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let comps = URLComponents(url: req.url, resolvingAgainstBaseURL: false)
            let q = comps?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if req.url.host == "image.tmdb.org" {
                return ArtworkHTTPResponse(status: 200, body: fakeJPEG062)
            }
            if path == "/3/tv/9101" {
                return jsonResponse062([
                    "id": 9101, "name": "时轨之门", "original_name": "Chrono Gate", "original_language": "ja",
                    "overview": "系列简介", "first_air_date": "2011-04-06", "episode_run_time": [24],
                    "poster_path": "/gate.jpg", "backdrop_path": "/gate-bg.jpg",
                    "seasons": [["season_number": 1, "name": "第 1 季", "episode_count": 24, "air_date": "2011-04-06"]],
                    "credits": ["cast": [["id": 1, "order": 0, "name": "林知夏", "character": "观测者"]]],
                ])
            }
            if path == "/3/tv/9101/season/1" {
                return jsonResponse062([
                    "season_number": 1, "name": "第 1 季", "air_date": "2011-04-06",
                    "episodes": [
                        ["episode_number": 1, "name": "开端", "overview": "第一集简介。", "runtime": 24],
                        ["episode_number": 2, "name": "遭遇", "overview": "第二集简介。", "runtime": 24],
                    ],
                ])
            }
            if path == "/3/search/movie" && q == "时轨之门" {
                return jsonResponse062(["results": [
                    ["id": 7001, "title": "时轨之门：雾港的回声", "release_date": "2013-04-20", "overview": "剧场版简介。"],
                    ["id": 7002, "title": "时轨之门23β：边界上的回响", "release_date": "2015-12-02", "overview": "OVA简介。"],
                ]])
            }
            if path == "/3/movie/7001" {
                return jsonResponse062([
                    "id": 7001, "title": "时轨之门：雾港的回声", "original_title": "Chrono Gate Movie", "original_language": "ja",
                    "overview": "剧场版简介。", "release_date": "2013-04-20", "runtime": 90,
                    "credits": ["cast": [], "crew": []],
                ])
            }
            if path == "/3/search/tv" && q == "时轨之门 0" {
                return jsonResponse062(["results": [
                    ["id": 9101, "name": "时轨之门", "first_air_date": "2011-04-06"],
                    ["id": 9102, "name": "时轨之门 0", "first_air_date": "2018-04-12", "overview": "续篇简介。"],
                ]])
            }
            if path == "/3/search/movie" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": []])
            }
            if path == "/3/search/tv" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": [
                    ["id": 9105, "name": "时轨之门：静默星图的计算", "first_air_date": "2014-10-14", "overview": "网络短篇简介。"],
                ]])
            }
            if path == "/3/tv/9102" {
                return jsonResponse062([
                    "id": 9102, "name": "时轨之门 0", "original_name": "Chrono Gate 0", "original_language": "ja",
                    "overview": "续篇详细简介。", "first_air_date": "2018-04-12", "episode_run_time": [24],
                    "seasons": [["season_number": 1, "name": "第 1 季", "episode_count": 24, "air_date": "2018-04-12"]],
                    "credits": ["cast": [["id": 2, "order": 0, "name": "周砚", "character": "助手"]]],
                ])
            }
            if path == "/3/tv/9102/season/1" {
                return jsonResponse062([
                    "season_number": 1, "name": "第 1 季", "air_date": "2018-04-12",
                    "episodes": [
                        ["episode_number": 1, "name": "零点的回响", "overview": "续篇第一集简介。", "runtime": 24],
                    ],
                ])
            }
            return jsonResponse062(["results": []])
        }

        let clock = Fake062Clock(start: Self.epoch)
        let online = OnlineArtworkService(
            transport: transport,
            clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true },
            isolated: false,
            minimumInterval: 0
        )
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true

        let home = FlayerHomeService(
            library: library,
            preferences: prefs,
            online: online,
            builder: HomeModelBuilder(fileExists: { _ in true }),
            isPassive: false,
            probeDuration: { url in
                if url == fogFile { return 90 * 60 }
                if url.path.contains("静默星图的计算") { return 12 * 60 }
                return 24 * 60
            }
        )
        defer { home.model.reader.close() }

        let items = [
            HomeItem(id: id1, url: s01Ep1, title: s01Ep1.lastPathComponent, season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: true, lastPlayed: Self.epoch),
            HomeItem(id: id2, url: s01Ep2, title: s01Ep2.lastPathComponent, season: 1, episode: 2, duration: 1440, resumePosition: 300, watched: false, lastPlayed: Self.epoch),
        ]
        let seriesTitle = HomeTitle(
            key: "时轨之门|2011", memberKeys: ["时轨之门|2011"], displayTitle: "时轨之门",
            kind: .series, guess: .anime, year: 2011,
            items: items, resumeItem: items[1], lastPlayed: Self.epoch, progress: 0.2,
            isFinished: false, isUnfinished: true, remainingSeconds: 1140, caption: .episode(season: 1, episode: 2), canReveal: true
        )

        let tally = ArtworkRequestTally()
        let model = TitleDetailModel(title: seriesTitle, home: home)
        await ArtworkRequestTally.$current.withValue(tally) {
            await model.run()
            await model.localReloadTask?.value
            await model.movieCandidatesTask?.value
            await model.unitResolutionTask?.value
            await model.durationProbeTask?.value
            for task in model.seasonLoadTasks.values { await task.value }
            for task in model.movieDetailTasks.values { await task.value }
        }

        let hasZeroRelated = model.local.relatedSeries.contains { $0.key == "0" && $0.tmdbSeriesID == "9102" && $0.episodes.count == 4 }
        let hasFogFilm = model.sortedFilms.contains { $0.unitFolderName == "雾港的回声" && $0.lockedTMDBMovieID == "7001" }
        let hasWebFilm = model.sortedFilms.contains { $0.unitFolderName == "静默星图的计算" && $0.lockedTMDBTVSeriesID == "9105" && $0.files.count == 4 }
        let hasOvaFilm = model.sortedFilms.contains { $0.lockedTMDBMovieID == "7002" }
        #expect(hasZeroRelated)
        #expect(hasFogFilm)
        #expect(hasWebFilm)
        #expect(!hasOvaFilm)

        let coldAPIRequests: [String] = transport.recordedRequests
            .filter { $0.url.host == "api.themoviedb.org" }
            .map { req in
                let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value
                return q.map { "\(req.url.path)?query=\($0)" } ?? req.url.path
            }
        #expect(!coldAPIRequests.contains(where: { $0.hasPrefix("/3/tv/9102") }))
        #expect(coldAPIRequests.count == 7)
        #expect(Set(coldAPIRequests) == Set([
            "/3/tv/9101",
            "/3/tv/9101/season/1",
            "/3/search/movie?query=时轨之门",
            "/3/search/movie?query=Chrono Gate",
            "/3/search/tv?query=时轨之门 0",
            "/3/search/movie?query=时轨之门 静默星图的计算",
            "/3/search/tv?query=时轨之门 静默星图的计算",
        ]))
        let tmdbTally = tally.byService[.tmdb] ?? 0
        #expect(tmdbTally >= coldAPIRequests.count)

        // Selecting `.related(key: "0")` lazily fetches `/3/tv/9102` and `/3/tv/9102/season/1`!
        model.select(season: .related(key: "0"))
        await model.relatedDetailTasks["0"]?.value
        for task in (model.relatedSeasonTasks["0"] ?? [:]).values { await task.value }
        #expect(model.relatedDetails["0"]?.title == "时轨之门 0")
        #expect(model.relatedSeasonData["0"]?[1]?.episodes.first?.name == "零点的回响")
        model.stop()
    }

    // MARK: 10. Migration of a 0.6.1 fixture database (D6)

    @Test @MainActor func migrationFrom061FixtureDatabaseIsAdditiveAndDowngradeSafe() throws {
        let dir = try makeTempDir062("flayer-migration-061")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("library.sqlite")
        let dirs = ArtworkDirectories.beside(databaseURL: dbURL)
        try FileManager.default.createDirectory(at: dirs.cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirs.userImages, withIntermediateDirectories: true)

        // Initialize the real schema via MediaLibrary, then roll back to exact 0.6.1 state (no online_match_cache).
        do {
            let seedLib = MediaLibrary(databaseURL: dbURL)
            seedLib.artworkStore?.close()
        }

        let zeroPath = "/Volumes/Drive/动漫/（2011）时轨之门/ 0/【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv"
        let skyPath = "/Volumes/Drive/动漫/（2009）晴空物話/第一季/Sky Tale S1 [01][Ma10p_2160p][x265_flac_ass].mkv"
        let specialPath = "/Volumes/Drive/动漫/（2011）时轨之门/Specials/OVA.mkv"

        let lockedZeroPoster = "locked_zero_poster.jpg"
        let lockedSkyPoster = "locked_sky_poster.jpg"
        try fakeJPEG062.write(to: dirs.cache.appendingPathComponent(lockedZeroPoster))
        try fakeJPEG062.write(to: dirs.cache.appendingPathComponent(lockedSkyPoster))

        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let seedSQL = """
        DROP TABLE IF EXISTS online_match_cache;
        PRAGMA user_version = 3;
        INSERT INTO media (id, path, kind, title, duration, last_played) VALUES
            (1, '\(zeroPath)', 'file', '【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv', 1440, 1760000000),
            (2, '\(skyPath)', 'file', 'Sky Tale S1 [01][Ma10p_2160p][x265_flac_ass].mkv', 1440, 1760000010);
        INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp, fetched_at, expires_at, attempts, user_locked, last_used_at, content_media, content_genres, matched_title, matched_year) VALUES
            ('零点的回响', 'online', 'tmdb', '9102', '\(lockedZeroPoster)', 14, 360, 540, '', 1760000000, NULL, 0, 1, 1760000000, 'tv', '16', '时轨之门 0', 2018),
            ('晴空物話|2009', 'online', 'tmdb', '8801', '\(lockedSkyPoster)', 14, 360, 540, '', 1760000000, NULL, 0, 1, 1760000000, 'tv', '16', '晴空物语', 2009);
        INSERT INTO media_identity (media_id, title, alt_title, year, season, season_end, episode, episode_end, kind, guess, series_key, provider_ids, source, identified_at) VALUES
            (1, '零点的回响', '', NULL, NULL, NULL, NULL, NULL, 'film', 'anime', '零点的回响', '{}', 'name', 1760000000),
            (2, '晴空物話', '', 2009, 1, NULL, NULL, NULL, 'episode', 'anime', '晴空物話|2009', '{}', 'name', 1760000000);
        INSERT INTO media_placement (path, role, series_key, tmdb_ref, updated_at) VALUES
            ('\(specialPath)', 'special', '时轨之门|2011', 'season0:1', 1760000000);
        """
        #expect(sqlite3_exec(rawDB, seedSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        let store = try ArtworkStore(databaseURL: dbURL, directories: dirs)
        defer { store.close() }

        // History OFF writes nothing!
        let offSummary = store.migrate061Identities(persistHistory: false)
        #expect(offSummary.migratedLockedEpisodeKeys == 0 && offSummary.healedEpisodes == 0)
        #expect(store.record(forKey: "时轨之门0") == nil)

        // History ON runs additive migration
        let summary = store.migrate061Identities(persistHistory: true)
        #expect(summary.migratedLockedEpisodeKeys == 1)
        #expect(summary.copiedLockedArtwork == 1)
        #expect(summary.healedEpisodes == 1)

        // 1. Locked episode-title row copied to composite key `时轨之门0` with its own duplicated image file
        let migratedArt = try #require(store.record(forKey: "时轨之门0"))
        #expect(migratedArt.userLocked == true)
        #expect(migratedArt.providerID == "9102")
        #expect(migratedArt.matchedTitle == "时轨之门 0")
        #expect(migratedArt.contentFacts?.media == .tv)
        #expect(!migratedArt.fileName.isEmpty && migratedArt.fileName != lockedZeroPoster)
        #expect(FileManager.default.fileExists(atPath: dirs.cache.appendingPathComponent(migratedArt.fileName).path))

        // 2. Old 0.6.1 artwork row stays intact for 0.6.1 downgrade!
        let oldArt = try #require(store.record(forKey: "零点的回响"))
        #expect(oldArt.userLocked == true && oldArt.providerID == "9102")
        #expect(FileManager.default.fileExists(atPath: dirs.cache.appendingPathComponent(lockedZeroPoster).path))

        // 3. media_identity rows healed (`零点的回响` -> `时轨之门0`, ep 1; `晴空物話|2009` ep NULL -> 1, key untouched!)
        let ident1 = try #require(store.identity(mediaID: 1))
        let ident2 = try #require(store.identity(mediaID: 2))
        #expect(ident1.seriesKey == "时轨之门0")
        #expect(ident1.episode == 1)
        #expect(ident1.kind == MediaTitleKind.episode)
        #expect(ident2.seriesKey == "晴空物話|2009")
        #expect(ident2.season == 1 && ident2.episode == 1)
        #expect(store.record(forKey: "晴空物話|2009")?.userLocked == true)

        // 4. media_placement untouched
        let placement = try #require(store.placement(forPath: specialPath))
        #expect(placement.role == MediaPlacementRole.special && placement.tmdbRef == "season0:1")

        // 5. Idempotent on second run
        let second = store.migrate061Identities(persistHistory: true)
        #expect(second.migratedLockedEpisodeKeys == 0 && second.healedEpisodes == 0 && second.copiedLockedArtwork == 0)

        // 6. PRAGMA user_version stays 3 and all written enum values are 0.6.1-readable
        var checkDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &checkDB) == SQLITE_OK)
        defer { sqlite3_close(checkDB) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(checkDB, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(stmt, 0) == 3)
        sqlite3_finalize(stmt)

        let knownKinds: Set<String> = ["film", "episode", "special", "unknown"]
        let knownMedia: Set<String> = ["movie", "tv"]
        let knownRoles: Set<String> = ["episode", "special", "film", "standalone"]
        #expect(sqlite3_prepare_v2(checkDB, "SELECT kind FROM media_identity;", -1, &stmt, nil) == SQLITE_OK)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let val = String(cString: sqlite3_column_text(stmt, 0))
            #expect(knownKinds.contains(val))
        }
        sqlite3_finalize(stmt)
        #expect(sqlite3_prepare_v2(checkDB, "SELECT content_media FROM artwork WHERE content_media IS NOT NULL;", -1, &stmt, nil) == SQLITE_OK)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let val = String(cString: sqlite3_column_text(stmt, 0))
            #expect(knownMedia.contains(val))
        }
        sqlite3_finalize(stmt)
        #expect(sqlite3_prepare_v2(checkDB, "SELECT role FROM media_placement;", -1, &stmt, nil) == SQLITE_OK)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let val = String(cString: sqlite3_column_text(stmt, 0))
            #expect(knownRoles.contains(val))
        }
        sqlite3_finalize(stmt)
    }

    // MARK: 11. UI PageModel: picker order/dividers, related & unmatched cards, multi-part film units, queues

    @Test func uiPageModelRelatedUnmatchedAndMultiPartFilmUnits() throws {
        let s1 = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/（2011）时轨之门/S01/E01.mkv"), title: "E01.mkv", season: 1, episode: 1, duration: 1440, resumePosition: 300, watched: false, lastPlayed: Self.epoch)
        let sp = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/v/（2011）时轨之门/Specials/SP01.mkv"), title: "SP01.mkv", season: 0, episode: 1, isSpecial: true, duration: 1440)
        let unnum = TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/v/（2011）时轨之门/bonus.mkv"), title: "bonus.mkv", duration: 600)

        let relMultiEps: [TitleDetailFile] = [
            TitleDetailFile(id: 101, url: URL(fileURLWithPath: "/v/（2011）时轨之门/ 0/S01E01.mkv"), title: "S01E01.mkv", season: 1, episode: 1, duration: 1440, watched: true),
            TitleDetailFile(id: 102, url: URL(fileURLWithPath: "/v/（2011）时轨之门/ 0/S02E03.mkv"), title: "S02E03.mkv", season: 2, episode: 3, duration: 1440, resumePosition: 720, lastPlayed: Self.epoch),
        ]
        let relGroup = TitleDetailRelatedSeries(
            key: "0", folderName: "0", compositeKey: "时轨之门0", compositeTitle: "时轨之门 0",
            tmdbSeriesID: "9102", matchedTitle: "时轨之门 0", matchedYear: 2018,
            folderURL: URL(fileURLWithPath: "/v/（2011）时轨之门/ 0"), episodes: relMultiEps
        )
        let unmatchedEps: [TitleDetailFile] = (1...3).map { n in
            TitleDetailFile(id: 200 + Int64(n), url: URL(fileURLWithPath: "/v/（2011）时轨之门/回廊记录/0\(n).mkv"), title: "0\(n).mkv", episode: n, duration: 1440)
        }
        let unmatchedGroup = TitleDetailRelatedSeries(
            key: "回廊记录", folderName: "回廊记录", compositeKey: "时轨之门回廊记录", compositeTitle: "时轨之门 回廊记录",
            tmdbSeriesID: nil, folderURL: URL(fileURLWithPath: "/v/（2011）时轨之门/回廊记录"), episodes: unmatchedEps
        )

        var webParts: [TitleDetailFile] = []
        for idx in 1...4 {
            let fileID: Int64 = 300 + Int64(idx)
            let partURL = URL(fileURLWithPath: "/v/（2011）时轨之门/静默星图的计算/0\(idx).mkv")
            let resumeSec: Double = idx == 2 ? 288.0 : 0.0
            let isWatched = idx < 2
            let played: Date? = idx <= 2 ? Self.epoch : nil
            webParts.append(TitleDetailFile(
                id: fileID, url: partURL, title: "0\(idx).mkv",
                duration: 720.0, resumePosition: resumeSec, watched: isWatched, lastPlayed: played
            ))
        }
        let multiPartFilm = TitleDetailMemberFilm(
            id: "web-unit", file: webParts[0], files: webParts,
            descriptor: .init(subtitle: "静默星图的计算"), unitFolderName: "静默星图的计算"
        )

        let local = TitleDetailLocal(
            titleKey: "时轨之门|2011", displayTitle: "时轨之门", year: 2011, kind: .series,
            files: [s1, sp, unnum], films: [multiPartFilm],
            relatedSeries: [unmatchedGroup, relGroup],
            fileExists: { _ in true }
        )

        // Picker order & startsSection dividers (UI spec §0)
        let options = TitleDetailEpisodes.options(local)
        #expect(options.map(\.id) == [.films, .specials, .numbered(1), .related(key: "0"), .relatedUnmatched(key: "回廊记录"), .unnumbered])
        #expect(options.map(\.startsSection) == [false, false, false, true, false, true])

        // initialSeason never picks a related group when playback is in parent series
        #expect(TitleDetailEpisodes.initialSeason(local) == .numbered(1))

        // Multi-season related series card & rows (UI spec §1)
        var relDetails = TMDBTitleDetails()
        relDetails.title = "时轨之门 0"
        relDetails.overview = "续篇简介。"
        relDetails.releaseDate = "2018-04-12"
        relDetails.seasons = [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 24)]
        let relCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: nil, enrichment: nil, seasonData: [:],
            selectedGroup: .related(key: "0"), selectedFilm: nil, filmMatch: nil, filmDetails: nil,
            relatedDetails: ["0": relDetails],
            relatedEnrichments: ["0": .ready(relDetails, freshness: .fresh)],
            relatedSeasonData: [:],
            missing: []
        ))
        #expect(relCard.transitionKey == "related:0")
        #expect(relCard.usesOwnPosterOnly == true)
        #expect(relCard.openStandaloneTitle == FL("打开单独页面"))
        #expect(relCard.resume?.caption.contains("2") == true && relCard.resume?.caption.contains("3") == true)

        let loadingCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: nil, enrichment: nil, seasonData: [:],
            selectedGroup: .related(key: "0"), selectedFilm: nil, filmMatch: nil, filmDetails: nil,
            relatedDetails: [:],
            relatedEnrichments: ["0": .loading],
            relatedSeasonData: [:],
            missing: []
        ))
        #expect(loadingCard.overviewArea == .skeleton)
        #expect(loadingCard.usesOwnPosterOnly == true)

        let relSeason = try #require(local.seasons.first(where: { $0.id == .related(key: "0") }))
        let relRows = TitleDetailEpisodes.rows(group: relSeason, local: local, season: nil, tmdbReady: false, missing: [])
        #expect(relRows[1].title.contains("2") && relRows[1].title.contains("3"))

        // Unmatched related group card (UI spec §2)
        let unmCard = try #require(TitleDetailCard.presentation(
            local: local, tmdb: nil, enrichment: nil, seasonData: [:],
            selectedGroup: .relatedUnmatched(key: "回廊记录"), selectedFilm: nil, filmMatch: nil, filmDetails: nil,
            missing: []
        ))
        #expect(unmCard.isUnmatchedRelated == true)
        #expect(unmCard.fallbackChip == FL("这一组没有单独的海报，显示的是剧集的"))
        if case .hint(let h) = unmCard.overviewArea {
            #expect(h.offersMatch == true && h.matchButtonTitle == FL("匹配…"))
        } else {
            Issue.record("Expected hint on unmatched related card")
        }

        // Multi-part film unit row, partial missing, card & queues (UI spec §3)
        let filmRows = TitleDetailFilms.rows(
            films: [multiPartFilm], matches: [:], movieDetails: [:],
            selectedFilmKey: "web-unit", missing: [304]
        )
        let row = try #require(filmRows.first)
        #expect(row.title == "静默星图的计算")
        #expect(row.isMissing == false)
        #expect(row.caption.contains(FL("4 部分")))
        #expect(row.caption.contains(FL("缺 1 部分")))
        #expect(row.parts.count == 4 && row.parts[3].isMissing == true)
        #expect(row.revealsFolder == true)
        #expect(row.accessibilityLabel.contains(FL("4 个部分")))

        // Queue isolation: related group plays ONLY related episodes; multi-part film queues all non-missing parts in order!
        let relQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: relMultiEps[0].url, missing: [], fileExists: { _ in true })
        #expect(relQueue.map(\.url) == relMultiEps.map(\.url))

        let filmQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: webParts[1].url, missing: [304], fileExists: { _ in true })
        #expect(filmQueue.map(\.url) == [webParts[0].url, webParts[1].url, webParts[2].url])
    }

    // MARK: 12. Fix Round 1 per-finding & Addendum A1–A4 regression tests

    @Test @MainActor func b1AndN6MigrationReplacesUnlockedRowAtNewKeyWaitsBeforeHomeStartAndAvoidsOrphans() async throws {
        let dir = try makeTempDir062("flayer-b1-n6")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("library.sqlite")
        let dirs = ArtworkDirectories.beside(databaseURL: dbURL)
        try FileManager.default.createDirectory(at: dirs.cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirs.userImages, withIntermediateDirectories: true)

        do {
            let seedLib = MediaLibrary(databaseURL: dbURL)
            seedLib.artworkStore?.close()
        }

        let zeroPath = "/Volumes/Drive/动漫/（2011）时轨之门/ 0/【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv"
        let starZeroPath = "/Volumes/Drive/动漫/（2012）星环战记/ 0/【01】【新星回声】.mkv"

        let lockedZeroFile = "locked_zero_b1.jpg"
        let unlockedWrongFile = "unlocked_wrong_b1.jpg"
        let lockedStarOldFile = "locked_star_old_n6.jpg"
        let lockedStarNewFile = "locked_star_new_n6.jpg"
        for name in [lockedZeroFile, unlockedWrongFile, lockedStarOldFile, lockedStarNewFile] {
            try fakeJPEG062.write(to: dirs.cache.appendingPathComponent(name))
        }

        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let seedSQL = """
        INSERT INTO media (id, path, kind, title, duration, last_played) VALUES
            (1, '\(zeroPath)', 'file', '【01】【零点的回响】【HEVC 3840×2160 FLAC】.mkv', 1440, 1760000000),
            (2, '\(starZeroPath)', 'file', '【01】【新星回声】.mkv', 1440, 1760000010);
        INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp, fetched_at, expires_at, attempts, user_locked, last_used_at, content_media, content_genres, matched_title, matched_year) VALUES
            ('零点的回响', 'online', 'tmdb', '9102', '\(lockedZeroFile)', 14, 360, 540, '', 1760000000, NULL, 0, 1, 1760000000, 'tv', '16', '时轨之门 0', 2018),
            ('时轨之门0', 'online', 'tmdb', '5555', '\(unlockedWrongFile)', 14, 360, 540, '', 1760000000, 1860000000, 0, 0, 1760000000, 'movie', '18', '错误电影', 2001),
            ('新星回声', 'online', 'tmdb', '8201', '\(lockedStarOldFile)', 14, 360, 540, '', 1760000000, NULL, 0, 1, 1760000000, 'tv', '16', '星环战记 0', 2019),
            ('星环战记0', 'online', 'tmdb', '8202', '\(lockedStarNewFile)', 14, 360, 540, '', 1760000000, NULL, 0, 1, 1760000000, 'tv', '16', '星环战记 0 锁定版', 2020);
        INSERT INTO media_identity (media_id, title, alt_title, year, season, season_end, episode, episode_end, kind, guess, series_key, provider_ids, source, identified_at) VALUES
            (1, '零点的回响', '', NULL, NULL, NULL, NULL, NULL, 'movie', 'anime', '零点的回响', '{}', 'name', 1760000000),
            (2, '新星回声', '', NULL, NULL, NULL, NULL, NULL, 'movie', 'anime', '新星回声', '{}', 'name', 1760000000);
        """
        #expect(sqlite3_exec(rawDB, seedSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        let library = MediaLibrary(databaseURL: dbURL)
        let store = try #require(library.artworkStore)
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false

        let home = FlayerHomeService(
            library: library,
            preferences: prefs,
            online: OnlineArtworkService(transport: Stub062Transport { _ in jsonResponse062([:]) }, isSwitchOn: { false }, isolated: true),
            builder: HomeModelBuilder(fileExists: { _ in true }),
            isPassive: false
        )
        defer { home.model.reader.close() }

        // FlayerHomeService.start() must finish migration BEFORE Home builds/produces (B1).
        home.start()
        await home.settled()
        await home.model.refreshAndWait()

        // B1: Locked `零点的回响` (TV 9102) replaced the unlocked row at `时轨之门0`, and Home's tile shows it as a series!
        let migrated = try #require(store.record(forKey: "时轨之门0"))
        #expect(migrated.userLocked == true)
        #expect(migrated.providerID == "9102")
        #expect(migrated.matchedTitle == "时轨之门 0")
        #expect(migrated.contentFacts?.media == .tv)
        #expect(!FileManager.default.fileExists(atPath: dirs.cache.appendingPathComponent(unlockedWrongFile).path))
        let zeroTile = try #require(home.model.model.title(forKey: "时轨之门0"))
        #expect(zeroTile.kind == .series)

        // N6: Already-locked `星环战记0` kept its existing lock (8202) and created ZERO orphan files in cache!
        let starLocked = try #require(store.record(forKey: "星环战记0"))
        #expect(starLocked.userLocked == true && starLocked.providerID == "8202" && starLocked.fileName == lockedStarNewFile)
        let cacheFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: dirs.cache.path)) ?? [])
        let expectedFiles: Set<String> = [lockedZeroFile, migrated.fileName, lockedStarOldFile, lockedStarNewFile]
        #expect(cacheFiles == expectedFiles)
    }

    @Test func s1TaggedSubfolderCompositeKeyMatchesAcrossParserHomeDriveAndDiscoverer() async throws {
        let tempRoot = try makeTempDir062("flayer-s1-tagged")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let seriesRoot = tempRoot.appendingPathComponent("动漫/（2011）时轨之门", isDirectory: true)
        let s01Dir = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let taggedA = seriesRoot.appendingPathComponent("雾港的回声 [BD 1080p]", isDirectory: true)
        let taggedB = seriesRoot.appendingPathComponent("[Group] 雾港的回声", isDirectory: true)
        for d in [s01Dir, taggedA, taggedB] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let s01File = s01Dir.appendingPathComponent("【S01】【01】【开端】.mkv")
        let fileA = taggedA.appendingPathComponent("01.mkv")
        let fileB = taggedB.appendingPathComponent("01.mkv")
        for f in [s01File, fileA, fileB] {
            FileManager.default.createFile(atPath: f.path, contents: Data(repeating: 0, count: 1024))
        }

        let discoverer = TitleDetailFolderDiscoverer(cacheLifetime: 0)
        let discovery = await discoverer.discoverAll(
            existingFiles: [TitleDetailFile(id: 1, url: s01File, title: s01File.lastPathComponent, season: 1, episode: 1, duration: 1440)],
            keys: ["时轨之门|2011"],
            isSeries: true
        )
        let unitA = try #require(discovery.units.first { $0.folderURL.lastPathComponent == "雾港的回声 [BD 1080p]" })
        let unitB = try #require(discovery.units.first { $0.folderURL.lastPathComponent == "[Group] 雾港的回声" })
        #expect(unitA.compositeTitle == "时轨之门 雾港的回声")
        #expect(unitA.compositeKey == "时轨之门雾港的回声")
        #expect(unitB.compositeTitle == "时轨之门 雾港的回声")
        #expect(unitB.compositeKey == "时轨之门雾港的回声")

        let builder = HomeModelBuilder(fileExists: { _ in true })
        for (idx, fileURL) in [fileA, fileB].enumerated() {
            let parsed = MediaTitleParser.parse(url: fileURL)
            let homeModel = builder.build(rows: [HomeMediaRow(mediaID: Int64(10 + idx), url: fileURL, libraryTitle: "01.mkv", duration: 5400, lastPlayed: Self.epoch)])
            let prepared = try #require(await ArtworkIdentifier.prepare(items: [ArtworkItem(mediaID: Int64(10 + idx), url: fileURL, libraryTitle: "01.mkv")]))
            let entry = NetworkShareEntry(url: fileURL, name: "01.mkv", kind: .media, size: 1024, modified: Self.epoch)
            let parents = ["动漫", "（2011）时轨之门", fileURL.deletingLastPathComponent().lastPathComponent]
            let driveDetail = try #require(DriveTitleDetailSource.make(.init(
                driveName: "TestDrive", folderNames: parents, entries: [entry], clicked: entry,
                stableURL: { $0.url }, watch: { _ in nil }
            )))
            #expect(parsed.titleKey == "时轨之门雾港的回声")
            #expect(homeModel.allTitles.first?.key == "时轨之门雾港的回声")
            #expect(prepared.key == "时轨之门雾港的回声")
            #expect(driveDetail.local.titleKey == "时轨之门雾港的回声")
        }
    }

    @Test func s2CrossTierOneToOnePreventsTier4FromClaimingMovieAlreadyMatchedInTier3() async throws {
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "时轨之门|2011", folderTitle: "时轨之门", folderYear: 2011,
            tmdbTitle: "时轨之门", tmdbOriginalTitle: "Chrono Gate", tmdbYear: 2011
        )
        let fogFile = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/（2011）时轨之门/雾港的回声/01.mkv"), title: "01.mkv", duration: 5400)
        let altFile = TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/v/（2011）时轨之门/雾港特别版/01.mkv"), title: "01.mkv", duration: 5400)
        let unitFog = TitleDetailDiscoveredUnit(
            key: "雾港的回声", folderName: "雾港的回声", folderURL: fogFile.url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "时轨之门 雾港的回声", compositeKey: "时轨之门雾港的回声",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [fogFile], classification: .filmLike
        )
        let unitAlt = TitleDetailDiscoveredUnit(
            key: "雾港特别版", folderName: "雾港特别版", folderURL: altFile.url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "时轨之门 雾港特别版", compositeKey: "时轨之门雾港特别版",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [altFile], classification: .filmLike
        )

        let offline = SeriesUnitResolver.resolveOffline(
            units: [unitFog, unitAlt],
            anchor: anchor,
            placementsByPath: [:],
            artworkRecords: [:],
            onlineMatchCache: [:],
            movieCandidates: [TMDBMovieCandidate(id: "7001", title: "时轨之门：雾港的回声", releaseDate: "2013-11-03")],
            movieDetails: [:],
            season0Episodes: [],
            seriesMedianEpisodeSeconds: 1440
        )
        #expect(offline.claimedMovieIDs.contains("7001"))
        #expect(offline.needsCompositeSearch.map(\.key) == ["雾港特别版"])

        let fetchers = UnitResolverFetchers(
            searchTMDB: { media, _ in
                guard media == .movie else { return .init([], didSendRequest: true) }
                return .init([UnitSearchCandidate(media: .movie, id: "7001", title: "时轨之门：雾港特别版", year: 2013)], didSendRequest: true)
            }
        )
        let online = await SeriesUnitResolver.resolveOnline(offline: offline, anchor: anchor, fetchers: fetchers)
        #expect(online.resolved["雾港特别版"] == .unmatched)
    }

    @Test @MainActor func s3NonTMDBRelatedLockAndMovieLockOnEpisodeUnitRespectProviderAndMedia() async throws {
        let dir = try makeTempDir062("flayer-s3-provider")
        defer { try? FileManager.default.removeItem(at: dir) }

        let seriesRoot = dir.appendingPathComponent("动漫/（2011）时轨之门", isDirectory: true)
        let s01Dir = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let bgmDir = seriesRoot.appendingPathComponent(" 0", isDirectory: true)
        let movieLockedDir = seriesRoot.appendingPathComponent("特别长篇", isDirectory: true)
        for d in [s01Dir, bgmDir, movieLockedDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let s01File = s01Dir.appendingPathComponent("【S01】【01】【开端】.mkv")
        FileManager.default.createFile(atPath: s01File.path, contents: Data(repeating: 0, count: 1024))
        for n in 1...3 {
            FileManager.default.createFile(atPath: bgmDir.appendingPathComponent("【0\(n)】【零点\(n)】.mkv").path, contents: Data(repeating: 0, count: 1024))
            FileManager.default.createFile(atPath: movieLockedDir.appendingPathComponent("【0\(n)】【长篇\(n)】.mkv").path, contents: Data(repeating: 0, count: 1024))
        }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        _ = try store.store(fakeArt062, key: "时轨之门|2011", source: .online, provider: "tmdb", providerID: "9101",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门", matchedYear: 2011)
        // Bangumi user-locked episode-like unit (`provider = "bangumi"`, `providerID = "12345"`).
        try store.lockMatch(key: "时轨之门0", provider: "bangumi", providerID: "12345",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门 0（Bangumi）", matchedYear: 2018)
        // TMDB movie user-locked on an episode-like unit (`content_media = "movie"`, `providerID = "7777"`).
        try store.lockMatch(key: "时轨之门特别长篇", provider: "tmdb", providerID: "7777",
                            contentFacts: PosterContentFacts(media: .movie, genreIDs: [16]), matchedTitle: "时轨之门：特别长篇剧场版", matchedYear: 2016)

        let src1 = MediaSource(url: s01File, kind: .file, title: s01File.lastPathComponent)
        _ = library.setWatched([src1], watched: false, persistHistory: true)
        library.saveResumePosition(source: src1, seconds: 100, duration: 1440)
        let id1 = try #require(library.item(for: s01File)?.id)
        try store.saveIdentity(MediaIdentityRecord(mediaID: id1, parsed: MediaTitleParser.parse(url: s01File)))

        let transport = Stub062Transport { req in
            if req.url.path == "/3/tv/12345" || req.url.path == "/3/tv/7777" {
                Issue.record("Must NEVER fetch /3/tv for Bangumi lock or movie lock: \(req.url.path)")
            }
            if req.url.path == "/3/tv/9101" {
                return jsonResponse062(["id": 9101, "name": "时轨之门", "original_language": "ja", "overview": "简介", "first_air_date": "2011-07-08",
                                        "seasons": [["season_number": 1, "episode_count": 12]], "credits": ["cast": [], "crew": []]])
            }
            if req.url.path == "/3/movie/7777" {
                return jsonResponse062(["id": 7777, "title": "时轨之门：特别长篇剧场版", "release_date": "2016-05-01", "runtime": 95, "credits": ["cast": [], "crew": []]])
            }
            return jsonResponse062(["results": []])
        }
        let online = OnlineArtworkService(
            transport: transport, clock: Fake062Clock(start: Self.epoch),
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: library, preferences: prefs, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false,
                                     probeDuration: { _ in 1440 })
        defer { home.model.reader.close() }

        let item = HomeItem(id: id1, url: s01File, title: s01File.lastPathComponent, season: 1, episode: 1, duration: 1440, resumePosition: 100, watched: false, lastPlayed: Self.epoch)
        let title = HomeTitle(key: "时轨之门|2011", memberKeys: ["时轨之门|2011"], displayTitle: "时轨之门", kind: .series, guess: .anime, year: 2011,
                              items: [item], resumeItem: item, lastPlayed: Self.epoch, progress: 0.1, isFinished: false, isUnfinished: true, remainingSeconds: 1340,
                              caption: .episode(season: 1, episode: 1), canReveal: true)
        let model = TitleDetailModel(title: title, home: home)
        await model.run()
        await model.localReloadTask?.value
        await model.movieCandidatesTask?.value
        await model.unitResolutionTask?.value

        // Bangumi lock stays a related group with provider == "bangumi", canFetchTMDBTVData == false, and ZERO /3/tv/12345 fetches!
        let bgmGroup = try #require(model.local.relatedSeries.first { $0.key == "0" })
        #expect(bgmGroup.provider == "bangumi" && bgmGroup.providerID == "12345")
        #expect(bgmGroup.isMatched == true && bgmGroup.canFetchTMDBTVData == false)
        model.select(season: .related(key: "0"))
        await model.relatedDetailTasks["0"]?.value

        // Movie lock on episode-like unit becomes a 剧场版 row (NOT relatedSeries), and ZERO /3/tv/7777 fetches!
        #expect(!model.local.relatedSeries.contains { $0.folderName == "特别长篇" })
        #expect(model.sortedFilms.contains { $0.lockedTMDBMovieID == "7777" && $0.files.count == 3 })
        let paths = transport.recordedPaths
        #expect(!paths.contains("/3/tv/12345") && !paths.contains("/3/tv/7777"))
        model.stop()
    }

    @Test @MainActor func s4TypoEnclosingFolderEnrichesAnchorTitlesAcrossHomeDriveAndSeriesPage() async throws {
        let dir = try makeTempDir062("flayer-s4-typo")
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        try store.lockMatch(
            key: "晴空物話|2009", provider: "tmdb", providerID: "8801",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "晴空物语", matchedYear: 2009
        )

        let unitURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2009）晴空物話/雾港的回声/01.mkv")
        let parsed = MediaTitleParser.parse(url: unitURL)
        let enriched = try #require(CompositeTitleContext.enriched(for: parsed, store: store))
        #expect(enriched.anchorTitles.contains("晴空物話"))
        #expect(enriched.anchorTitles.contains("晴空物语"))

        let realJPEG = ArtworkTestSupport.jpeg(width: 320, height: 480, seed: 11)
        let transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: realJPEG) }
            if req.url.path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500", "original"]]])
            }
            if req.url.path == "/3/search/movie" {
                return jsonResponse062(["results": [
                    ["id": 7701, "title": "晴空物语：雾港的回声", "release_date": "2013-11-03", "poster_path": "/sky-fog.jpg", "genre_ids": [16]],
                ]])
            }
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock(start: Date())
        let now = clock.now()
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let onPolicy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let driveLookup = LiveDriveOnlineLookup(
            online: online, artworkStore: store, language: { "zh-Hans" }, clock: { now }, policyProvider: { onPolicy }
        )
        let query = try #require(DriveLookupQuery(parsed: parsed, kind: .film))
        let driveOutcome = await driveLookup.lookup(query, policy: onPolicy, includeDetails: false)
        if case .matched(let match) = driveOutcome {
            #expect(match.providerID == "7701")
            #expect(match.title == "晴空物语：雾港的回声")
        } else {
            Issue.record("Expected Drive composite lookup to accept TMDB title using enriched anchor `晴空物语`")
        }

        // Now clear cache and verify Home's ArtworkResolver ALSO enriches `晴空物语` and accepts movie 7701!
        try store.clearAutomatic()
        try store.lockMatch(
            key: "晴空物話|2009", provider: "tmdb", providerID: "8801",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "晴空物语", matchedYear: 2009
        )
        let tmdb = try #require(online.tmdbClient())
        let producer = ArtworkProducer(providers: [tmdb], onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: store, producer: producer, clock: { now })
        let homeOutcome = await resolver.resolve(ArtworkItem(mediaID: 42, url: unitURL, libraryTitle: "01.mkv"), onlineAllowed: true)
        #expect(homeOutcome.record?.providerID == "7701")
        #expect(homeOutcome.record?.matchedTitle == "晴空物语：雾港的回声")
    }

    @Test func s5CompareEpisodesIsStrictWeakOrderAcrossMixedNilAndNumberedSeasons() {
        let files: [TitleDetailFile] = [
            TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/a.mkv"), title: "S01E05.mkv", season: 1, episode: 5),
            TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/v/b.mkv"), title: "E03.mkv", season: nil, episode: 3),
            TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/v/c.mkv"), title: "S02E01.mkv", season: 2, episode: 1),
            TitleDetailFile(id: 4, url: URL(fileURLWithPath: "/v/d.mkv"), title: "S01E01.mkv", season: 1, episode: 1),
            TitleDetailFile(id: 5, url: URL(fileURLWithPath: "/v/e.mkv"), title: "E01.mkv", season: nil, episode: 1),
            TitleDetailFile(id: 6, url: URL(fileURLWithPath: "/v/f.mkv"), title: "Bonus.mkv", season: nil, episode: nil),
        ]
        // Verify strict weak ordering axioms on every triple!
        for a in files {
            #expect(!TitleDetailLocal.compareEpisodes(a, a))
            for b in files {
                if TitleDetailLocal.compareEpisodes(a, b) {
                    #expect(!TitleDetailLocal.compareEpisodes(b, a))
                }
                for c in files {
                    if TitleDetailLocal.compareEpisodes(a, b) && TitleDetailLocal.compareEpisodes(b, c) {
                        #expect(TitleDetailLocal.compareEpisodes(a, c))
                    }
                }
            }
        }
        let expectedOrder: [Int64] = [4, 1, 3, 5, 2, 6]
        let permutations: [[Int]] = [
            [0, 1, 2, 3, 4, 5],
            [5, 4, 3, 2, 1, 0],
            [2, 0, 5, 1, 4, 3],
            [1, 2, 0, 3, 5, 4],
        ]
        for perm in permutations {
            let sorted = perm.map { files[$0] }.sorted(by: TitleDetailLocal.compareEpisodes)
            #expect(sorted.map(\.id) == expectedOrder)
        }
    }

    @Test @MainActor func s6UnitOfflineStateLoadsOffMainActorAndFeedsRecomputeWithoutMainThreadSQLite() async throws {
        let dir = try makeTempDir062("flayer-s6-offmain")
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        try store.lockMatch(
            key: "时轨之门0", provider: "tmdb", providerID: "9102",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            matchedTitle: "时轨之门 0", matchedYear: 2018
        )

        let unitFile = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/（2011）时轨之门/ 0/【01】【零点的回响】.mkv"), title: "【01】【零点的回响】.mkv", episode: 1, duration: 1440)
        let unit = TitleDetailDiscoveredUnit(
            key: "0", folderName: "0", folderURL: unitFile.url.deletingLastPathComponent(),
            isWeakUnit: true, compositeTitle: "时轨之门 0", compositeKey: "时轨之门0",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [unitFile], classification: .episodeLike
        )
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(
            library: library, preferences: prefs,
            online: OnlineArtworkService(transport: Stub062Transport { _ in jsonResponse062([:]) }, isSwitchOn: { false }, isolated: true),
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false
        )
        defer { home.model.reader.close() }
        let state = await home.titleDetail.loadUnitOfflineState(for: [unit], anchorKey: "时轨之门|2011")
        #expect(state.artwork["时轨之门0"]?.providerID == "9102")
        #expect(state.artwork["时轨之门0"]?.userLocked == true)
    }

    @Test @MainActor func s7AndVisualFixesRenderFixturesAreInventedAndShowRequiredRowsAndMetaOrder() throws {
        let dummyItem = HomeItem(id: 1, url: URL(fileURLWithPath: "/v/（2011）时轨之门/S01/01.mkv"), title: "01.mkv", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: false, lastPlayed: Self.epoch)
        let dummyTitle = HomeTitle(
            key: "时轨之门|2011", memberKeys: ["时轨之门|2011"], displayTitle: "时轨之门", kind: .series, guess: .anime, year: 2011,
            items: [dummyItem], resumeItem: dummyItem, lastPlayed: Self.epoch, progress: 0, isFinished: false, isUnfinished: false, remainingSeconds: 0,
            caption: .none, canReveal: false
        )
        let relatedFixture = FlayerRenderDetail.fixture(.seriesRelated, title: dummyTitle)
        var allCreators: [String] = []
        if case .ready(let d, _)? = relatedFixture.enrichment {
            allCreators.append(contentsOf: d.creators.map(\.name))
            #expect(d.overview?.contains("观测塔") == true)
        }
        if let rel0 = relatedFixture.relatedDetails["0"] {
            allCreators.append(contentsOf: rel0.creators.map(\.name))
            #expect(rel0.overview?.contains("观测塔") == true)
        }
        #expect(allCreators.contains("顾临海") && allCreators.contains("江观潮"))
        let rel0EpTitles = (relatedFixture.relatedSeasonData["0"]?[1]?.episodes ?? []).compactMap(\.name)
        #expect(rel0EpTitles.prefix(4) == ["零点的回响", "闭环曲线", "冬港潮汐表", "雾钟的刻度"])

        // Visual MUST-FIX 2: E2 partly watched, E3 has no still & no local frame.
        let relGroup = try #require(relatedFixture.local.relatedSeries.first { $0.key == "0" })
        #expect(relGroup.episodes[1].isResumable == true)
        #expect(relGroup.episodes[2].frameThumbnailFile == nil)
        #expect(relatedFixture.relatedSeasonData["0"]?[1]?.episodes[2].still == nil)

        // Visual POLISH 1 & 3: `静默星图的计算` has year 2021 and `4 部分` appears BEFORE `位于 …` in card metaLine!
        let filmUnitsFixture = FlayerRenderDetail.fixture(.seriesFilmUnits, title: dummyTitle)
        let webFilm = try #require(filmUnitsFixture.local.films.first { $0.id == "chrono-film-web" })
        #expect(webFilm.matchedYear == 2021)
        let card = try #require(TitleDetailCard.presentation(
            local: filmUnitsFixture.local, tmdb: nil, enrichment: filmUnitsFixture.enrichment, seasonData: [:],
            selectedGroup: .films, selectedFilm: webFilm, filmMatch: nil, filmDetails: nil, missing: []
        ))
        #expect(card.eyebrow.contains("2021"))
        let partsRange = try #require(card.metaLine.range(of: FL("4 部分")))
        let pathRange = try #require(card.metaLine.range(of: "位于"))
        #expect(partsRange.lowerBound < pathRange.lowerBound)

        // Visual MUST-FIX 1: related episode rows have nil placementSection but non-empty row menu!
        #expect(TitleDetailRowMenu.PlacementSection.forEpisodeRow(groupID: .related(key: "0"), hasManualPlacement: false, isDrive: false) == nil)
        let rowMenu = TitleDetailRowMenu.entries(isMissing: false, offersFromStart: true, canReveal: true,
                                                 marking: .init(isWatched: false, includesCopyName: false), alternates: [], canRemoveFromRecent: false)
        #expect(!rowMenu.isEmpty)
    }

    @Test func s9UnitClassificationExplicitSeasonEpisodeNormalLengthVsShortWebSeries() {
        let explicitNormal: [TitleDetailFile] = (1...3).map { n in
            TitleDetailFile(id: Int64(n), url: URL(fileURLWithPath: "/v/Show/Arc/【S01】【0\(n)】.mkv"), title: "【S01】【0\(n)】.mkv", season: 1, episode: n, duration: 24 * 60)
        }
        #expect(TitleDetailFolderDiscoverer.classifyUnit(
            files: explicitNormal, isWeakUnit: false, seriesMedianEpisodeSeconds: 24 * 60
        ) == .episodeLike)

        let explicitS01E: [TitleDetailFile] = (1...3).map { n in
            TitleDetailFile(id: Int64(10 + n), url: URL(fileURLWithPath: "/v/Show/Arc/Show S01E0\(n).mkv"), title: "Show S01E0\(n).mkv", season: 1, episode: n, duration: 23 * 60)
        }
        #expect(TitleDetailFolderDiscoverer.classifyUnit(
            files: explicitS01E, isWeakUnit: false, seriesMedianEpisodeSeconds: 24 * 60
        ) == .episodeLike)

        let shortWeb: [TitleDetailFile] = (1...4).map { n in
            TitleDetailFile(id: Int64(20 + n), url: URL(fileURLWithPath: "/v/Show/静默星图的计算/0\(n).mkv"), title: "0\(n).mkv", season: nil, episode: nil, duration: 12 * 60)
        }
        #expect(TitleDetailFolderDiscoverer.classifyUnit(
            files: shortWeb, isWeakUnit: false, seriesMedianEpisodeSeconds: 24 * 60
        ) == .filmLike)
    }

    @Test @MainActor func s10MigrationHealUpdatesEpisodeWithoutFlippingNonUnknownKind() throws {
        let dir = try makeTempDir062("flayer-s10-heal")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("library.sqlite")
        let dirs = ArtworkDirectories.beside(databaseURL: dbURL)
        do {
            let seedLib = MediaLibrary(databaseURL: dbURL)
            seedLib.artworkStore?.close()
        }

        let path1 = "/Volumes/Drive/动漫/（2009）晴空物話/第一季/Sky Tale S1 [01][Ma10p_2160p].mkv"
        let path2 = "/Volumes/Drive/动漫/（2009）晴空物話/第一季/Sky Tale S1 [02][Ma10p_2160p].mkv"
        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let sql = """
        INSERT INTO media (id, path, kind, title, duration, last_played) VALUES
            (1, '\(path1)', 'file', 'Sky Tale S1 [01][Ma10p_2160p].mkv', 1440, 1760000000),
            (2, '\(path2)', 'file', 'Sky Tale S1 [02][Ma10p_2160p].mkv', 1440, 1760000010);
        INSERT INTO media_identity (media_id, title, alt_title, year, season, season_end, episode, episode_end, kind, guess, series_key, provider_ids, source, identified_at) VALUES
            (1, '晴空物話', '', 2009, 1, NULL, NULL, NULL, 'movie', 'anime', '晴空物話|2009', '{}', 'name', 1760000000),
            (2, '晴空物話', '', 2009, 1, NULL, NULL, NULL, 'unknown', 'anime', '晴空物話|2009', '{}', 'name', 1760000000);
        """
        #expect(sqlite3_exec(rawDB, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        let store = try ArtworkStore(databaseURL: dbURL, directories: dirs)
        defer { store.close() }
        let summary = store.migrate061Identities(persistHistory: true)
        #expect(summary.healedEpisodes == 2)

        let id1 = try #require(store.identity(mediaID: 1))
        let id2 = try #require(store.identity(mediaID: 2))
        #expect(id1.episode == 1 && id1.season == 1)
        #expect(id1.kind == .movie, "D4.3/S10: must NOT flip stored non-unknown kind")
        #expect(id2.episode == 2 && id2.season == 1)
        #expect(id2.kind == .episode, "D4.3/S10: unknown kind heals to parsed kind")
    }

    @Test func n1MatchCoalescerKeyPromotionAndCancellationOnLastWaiterLeave() async throws {
        // 1. Different providerIDs produce distinct flights.
        let idTransport = Stub062Transport { req in
            if req.url.path.contains("/3/find/") {
                return jsonResponse062(["tv_results": [["id": 9101, "name": "时轨之门", "first_air_date": "2011-07-08"]]])
            }
            return jsonResponse062(["results": [["id": 9101, "name": "时轨之门", "first_air_date": "2011-07-08"]]])
        }
        let clock = Fake062Clock(start: Self.epoch)
        let tmdb1 = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-key-n1"), origin: .saved),
            queue: ArtworkRequestQueue(transport: idTransport, clock: clock, minimumInterval: 0),
            clock: clock, userAgent: "FlayerTests/1.0"
        )
        let qNoID = ArtworkQuery(title: "时轨之门", year: 2011, kind: .series)
        let qWithID = ArtworkQuery(title: "时轨之门", year: 2011, kind: .series, providerIDs: ["imdb": "tt1234567"])
        async let r1 = tmdb1.match(for: qNoID)
        async let r2 = tmdb1.match(for: qWithID)
        _ = try await (r1, r2)
        #expect(idTransport.recordedPaths.count >= 2)

        // 2. Interactive caller joining a queued background search promotes it ahead of another queued background search!
        let counter = Concurrency062Counter()
        let gate = LaneGate062()
        defer { gate.release() }
        let laneTransport = Stub062Transport { req in
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? req.url.lastPathComponent
            _ = counter.enter(q)
            if q == "BlockerShow" { await gate.occupy() }
            counter.leave()
            return jsonResponse062(["results": [["id": 9101, "name": q, "first_air_date": "2011-07-08"]]])
        }
        let laneQueue = ArtworkRequestQueue(transport: laneTransport, clock: clock, minimumInterval: 0, maximumInFlight: 1)
        let tmdb2 = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-key-n1"), origin: .saved),
            queue: laneQueue, clock: clock, userAgent: "FlayerTests/1.0"
        )
        await gate.observe(laneQueue)
        await tmdb2.setMatchPromotionHook { token, queue in
            await queue.promote(token: token)
            gate.didPromote()
        }
        let blocker = Task {
            try await ArtworkRequestLane.$current.withValue(.background) {
                try await tmdb2.match(for: ArtworkQuery(title: "BlockerShow", year: 2011, kind: .series))
            }
        }
        try await gate.wait(for: .occupied)
        let bgFirst = Task {
            try await ArtworkRequestLane.$current.withValue(.background) {
                try await tmdb2.match(for: ArtworkQuery(title: "BgFirstShow", year: 2011, kind: .series))
            }
        }
        try await gate.wait(for: .queued(.background))
        let bgPromoted = Task {
            try await ArtworkRequestLane.$current.withValue(.background) {
                try await tmdb2.match(for: ArtworkQuery(title: "PromotedShow", year: 2011, kind: .series))
            }
        }
        try await gate.wait(for: .queued(.background))
        let interactiveJoiner = Task {
            try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await tmdb2.match(for: ArtworkQuery(title: "PromotedShow", year: 2011, kind: .series))
            }
        }
        try await gate.wait(for: .promoted)
        gate.release()
        let (_, _, promoted, joined) = try await (blocker.value, bgFirst.value, bgPromoted.value, interactiveJoiner.value)
        #expect(promoted == joined)
        #expect(counter.startOrder == ["BlockerShow", "PromotedShow", "BgFirstShow"])

        // 3. Cancelling all waiters cancels the underlying in-flight coalesced task!
        final class CancelBox: @unchecked Sendable {
            let lock = NSLock()
            var cancelled = false
        }
        let cancelBox = CancelBox()
        let cancelTransport = Stub062Transport { _ in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                cancelBox.lock.withLock { cancelBox.cancelled = true }
                throw error
            }
            return jsonResponse062(["results": []])
        }
        let cancelTMDB = TMDBClient(
            key: ResolvedMetadataKey(secret: MetadataSecret("test-key-n1-cancel"), origin: .saved),
            queue: ArtworkRequestQueue(transport: cancelTransport, clock: clock, minimumInterval: 0),
            clock: clock, userAgent: "FlayerTests/1.0"
        )
        let w1 = Task { try await cancelTMDB.match(for: ArtworkQuery(title: "CancelMe", year: 2011, kind: .series)) }
        let w2 = Task { try await cancelTMDB.match(for: ArtworkQuery(title: "CancelMe", year: 2011, kind: .series)) }
        try await Task.sleep(for: .milliseconds(25))
        w1.cancel()
        try await Task.sleep(for: .milliseconds(15))
        #expect(!cancelBox.lock.withLock { cancelBox.cancelled }, "Underlying flight stays alive while second waiter remains")
        w2.cancel()
        _ = try? await w1.value
        _ = try? await w2.value
        try await Task.sleep(for: .milliseconds(30))
        #expect(cancelBox.lock.withLock { cancelBox.cancelled }, "Underlying flight cancels once last waiter leaves")
    }

    @Test func n2PartCountLocalizationReadsCleanlyForOneAndManyAcrossLocales() {
        for lang in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(lang) {
                let p1 = FL("\(1) 部分")
                let p4 = FL("\(4) 部分")
                let m1 = FL("缺 \(1) 部分")
                let m2 = FL("缺 \(2) 部分")
                #expect(p1.contains("1") && p4.contains("4") && m1.contains("1") && m2.contains("2"))
                for bad in ["1 parts", "1 Teile", "1 partes", "1 parties"] {
                    #expect(!p1.contains(bad), "Ungrammatical singular in \(lang.rawValue): \(p1)")
                    #expect(!m1.contains(bad), "Ungrammatical singular in \(lang.rawValue): \(m1)")
                }
            }
        }
    }

    @Test @MainActor func n3FilmLikeTVWebSeriesUnitFoldsIntoParentFilmsOnHomeWhileGuard6bStays() throws {
        let dir = try makeTempDir062("flayer-n3-webfilm")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: dbURL)
        let store = try #require(library.artworkStore)

        let s01URL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/S01/【S01】【01】【开端】.mkv")
        let webURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/静默星图的计算/01.mkv")
        let zeroURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/ 0/【01】【零点的回响】.mkv")

        for (url, dur) in [(s01URL, 1440.0), (webURL, 720.0), (zeroURL, 1440.0)] {
            let src = MediaSource(url: url, kind: .file, title: url.lastPathComponent)
            _ = library.setWatched([src], watched: false, persistHistory: true)
            library.saveResumePosition(source: src, seconds: 100, duration: dur)
            let mid = try #require(library.item(for: url)?.id)
            try store.saveIdentity(MediaIdentityRecord(mediaID: mid, parsed: MediaTitleParser.parse(url: url)))
        }
        let now = Date()
        // Parent series
        _ = try store.store(fakeArt062, key: "时轨之门|2011", source: .online, provider: "tmdb", providerID: "9101",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门", matchedYear: 2011)
        // Film-like web series unit matched to TV with `unit_role = "film"`!
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "film", fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ), ifGeneration: store.currentGeneration)
        _ = try store.store(fakeArt062, key: "时轨之门静默星图的计算", source: .online, provider: "tmdb", providerID: "9105",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014)
        // Episode-like sequel ` 0/` matched to TV with `unit_role = "series"` (Guard 6b must still keep it separate!).
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门0", kind: "series", provider: "tmdb", providerID: "9102",
            matchedTitle: "时轨之门 0", matchedYear: 2018,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "series", fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ), ifGeneration: store.currentGeneration)
        _ = try store.store(fakeArt062, key: "时轨之门0", source: .online, provider: "tmdb", providerID: "9102",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门 0", matchedYear: 2018)

        let reader = HomeLibraryReader(databaseURL: dbURL)
        defer { reader.close() }
        let rows = reader.rows()
        #expect(reader.queryCount == 1, "Single SQLite query invariant preserved")
        let home = HomeModelBuilder(fileExists: { _ in true }).build(rows: rows)

        let parent = try #require(home.title(forKey: "时轨之门|2011"))
        #expect(parent.memberFilms.count == 1)
        #expect(parent.memberFilms[0].title.key == "时轨之门静默星图的计算")
        #expect(home.title(forKey: "时轨之门静默星图的计算") == nil, "Folded into parent memberFilms on Home")
        #expect(home.title(forKey: "时轨之门0")?.kind == .series, "Guard 6b keeps non-film TV sequel as its own series tile")
    }

    @Test func n4FilmLikeTier4RetriesDistinctFolderAnchorTitle() async throws {
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "晴空物話|2009", folderTitle: "晴空物話", folderYear: 2009,
            tmdbTitle: "晴空物语", tmdbOriginalTitle: "Sky Tale", tmdbYear: 2009, genreIDs: [16]
        )
        let f = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/（2009）晴空物話/回声序章/01.mkv"), title: "01.mkv", duration: 5400)
        let unit = TitleDetailDiscoveredUnit(
            key: "回声序章", folderName: "回声序章", folderURL: f.url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "晴空物話 回声序章", compositeKey: "晴空物話回声序章",
            anchorTitle: "晴空物話", anchorYear: 2009, files: [f], classification: .filmLike
        )
        let offline = SeriesUnitResolver.OfflineResolutionOutput(resolved: [:], needsCompositeSearch: [unit])
        final class QueryLog: @unchecked Sendable {
            let lock = NSLock()
            var queries: [String] = []
        }
        let log = QueryLog()
        let fetchers = UnitResolverFetchers(
            searchTMDB: { media, query in
                log.lock.withLock { log.queries.append("\(media.rawValue):\(query)") }
                if media == .movie && query == "晴空物話 回声序章" {
                    return .init([UnitSearchCandidate(media: .movie, id: "8501", title: "晴空物話：回声序章", year: 2012, genreIDs: [16])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            }
        )
        let out = await SeriesUnitResolver.resolveOnline(offline: offline, anchor: anchor, fetchers: fetchers)
        if case .filmMovie(_, let id, _, _, _, _, _, _) = out.resolved["回声序章"] {
            #expect(id == "8501")
        } else {
            Issue.record("Expected film-like Tier 4 to retry with distinct folder anchor `晴空物話`")
        }
        #expect(log.lock.withLock { log.queries }.contains("movie:晴空物話 回声序章"))
    }

    @Test func n5SharedShelfKeeps061RootAssignmentUnchanged() throws {
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let home = builder.build(rows: [
            HomeMediaRow(mediaID: 1, url: URL(fileURLWithPath: "/private/fixture/MyShelf/ShowA/S01/ShowA S01E01.mkv"), libraryTitle: "ShowA S01E01.mkv", duration: 1440, lastPlayed: Self.epoch),
            HomeMediaRow(mediaID: 2, url: URL(fileURLWithPath: "/private/fixture/MyShelf/ShowA/Movies/FilmA.mkv"), libraryTitle: "FilmA.mkv", duration: 6000, lastPlayed: Self.epoch),
            HomeMediaRow(mediaID: 3, url: URL(fileURLWithPath: "/private/fixture/MyShelf/ShowB/S01/ShowB S01E01.mkv"), libraryTitle: "ShowB S01E01.mkv", duration: 1440, lastPlayed: Self.epoch),
            HomeMediaRow(mediaID: 4, url: URL(fileURLWithPath: "/private/fixture/MyShelf/ShowB/Movies/FilmB.mkv"), libraryTitle: "FilmB.mkv", duration: 6000, lastPlayed: Self.epoch),
        ])
        let showA = try #require(home.title(forKey: "showa"))
        let showB = try #require(home.title(forKey: "showb"))
        #expect(showA.memberFilms.count == 1 && showA.memberFilms[0].title.items.contains { $0.id == 2 })
        #expect(showB.memberFilms.count == 1 && showB.memberFilms[0].title.items.contains { $0.id == 4 })
    }

    @Test @MainActor func a1UnifiedUnitResolverMatchReusedAcrossSeriesPageHomeAndDriveWithZeroRequests() async throws {
        let dir = try makeTempDir062("flayer-a1-reuse")
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let now = Date()
        let realJPEG = ArtworkTestSupport.jpeg(width: 320, height: 480, seed: 19)

        let unitURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/雾港的回声/01.mkv")
        let unitFile = TitleDetailFile(id: 1, url: unitURL, title: "01.mkv", duration: 5400)
        let unit = TitleDetailDiscoveredUnit(
            key: "雾港的回声", folderName: "雾港的回声", folderURL: unitURL.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "时轨之门 雾港的回声", compositeKey: "时轨之门雾港的回声",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [unitFile], classification: .filmLike
        )
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "时轨之门|2011", folderTitle: "时轨之门", folderYear: 2011,
            tmdbTitle: "时轨之门", tmdbYear: 2011, genreIDs: [16]
        )
        let gen = store.currentGeneration
        let seedFetchers = UnitResolverFetchers(
            searchTMDB: { media, _ in
                guard media == .movie else { return .init([], didSendRequest: true) }
                return .init([UnitSearchCandidate(media: .movie, id: "7001", title: "时轨之门：雾港的回声", year: 2013, posterPath: "/fog.jpg", genreIDs: [16])], didSendRequest: true)
            },
            writeCache: { rec in try? store.saveOnlineMatch(rec, ifGeneration: gen) },
            now: { now }
        )
        let offline = SeriesUnitResolver.OfflineResolutionOutput(resolved: [:], needsCompositeSearch: [unit])
        let out = await SeriesUnitResolver.resolveOnline(offline: offline, anchor: anchor, fetchers: seedFetchers)
        if case .filmMovie(_, let id, _, _, _, _, _, _) = out.resolved["雾港的回声"] {
            #expect(id == "7001")
        } else {
            Issue.record("Expected Series Page unit resolver to resolve and cache 7001")
        }

        // Now BOTH Drive Detail AND Home reuse the cached match with ZERO /search requests!
        let zeroSearchTransport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: realJPEG) }
            if req.url.path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500", "original"]]])
            }
            Issue.record("A1 violation: unexpected search request when shared cache already holds unit match: \(req.url.absoluteString)")
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock(start: now)
        let online = OnlineArtworkService(
            transport: zeroSearchTransport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let onPolicy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let driveLookup = LiveDriveOnlineLookup(online: online, artworkStore: store, language: { "zh-Hans" }, clock: { now }, policyProvider: { onPolicy })
        let parsed = MediaTitleParser.parse(url: unitURL)
        let query = try #require(DriveLookupQuery(parsed: parsed, kind: .film))
        let driveOutcome = await driveLookup.lookup(query, policy: onPolicy, includeDetails: false)
        if case .matched(let m) = driveOutcome {
            #expect(m.providerID == "7001")
        } else {
            Issue.record("Expected Drive Detail to reuse Series Page match with zero searches")
        }

        let tmdb = try #require(online.tmdbClient())
        let resolver = ArtworkResolver(store: store, producer: ArtworkProducer(providers: [tmdb], onlineEnabled: true, sampleFrames: false), clock: { now })
        let homeOutcome = await resolver.resolve(ArtworkItem(mediaID: 1, url: unitURL, libraryTitle: "01.mkv"), onlineAllowed: true)
        #expect(homeOutcome.record?.providerID == "7001")
        #expect(!zeroSearchTransport.recordedPaths.contains(where: { $0.contains("/search/") }))
    }

    @Test @MainActor func a2NumericUnitsResolveToRelatedSeriesOrAnchorSeasonAndHomeFoldsSeason() async throws {
        // Unicode Roman numerals & full-width digits recognized as weak unit labels (width-folded to ASCII Roman / digits).
        #expect(MediaTitleParser.weakUnitFolderLabel("Ⅱ") == "II")
        #expect(MediaTitleParser.weakUnitFolderLabel("Ⅻ") == "XII")
        #expect(MediaTitleParser.weakUnitFolderLabel("２") == "2")
        #expect(MediaTitleParser.weakUnitNumericValue("Ⅱ") == 2)
        #expect(MediaTitleParser.weakUnitNumericValue("Ⅻ") == 12)
        #expect(MediaTitleParser.weakUnitNumericValue("０") == 0)

        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "星环战记|2012", folderTitle: "星环战记", folderYear: 2012,
            tmdbTitle: "星环战记", tmdbYear: 2012,
            tmdbSeasons: [
                TMDBSeasonSummary(seasonNumber: 0, name: "特别篇", episodeCount: 3),
                TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", episodeCount: 12),
                TMDBSeasonSummary(seasonNumber: 2, name: "第 2 季", episodeCount: 12),
            ],
            genreIDs: [16]
        )
        let makeUnit: (String) -> TitleDetailDiscoveredUnit = { folder in
            let files = (1...3).map { n in
                TitleDetailFile(id: Int64(n), url: URL(fileURLWithPath: "/v/（2012）星环战记/\(folder)/0\(n).mkv"), title: "0\(n).mkv", episode: n, duration: 1440)
            }
            let id = MediaTitleParser.unitCompositeIdentity(enclosingTitle: "星环战记", enclosingYear: 2012, subfolderName: folder)!
            return TitleDetailDiscoveredUnit(
                key: id.unitTitle, folderName: id.unitTitle, folderURL: files[0].url.deletingLastPathComponent(),
                isWeakUnit: id.isWeakUnit, compositeTitle: id.compositeTitle, compositeKey: id.compositeKey,
                anchorTitle: "星环战记", anchorYear: 2012, roleWord: id.roleWord, files: files, classification: .episodeLike
            )
        }

        // 1. `2/` with TMDB having `星环战记 2` -> relatedTV
        let u2Related = makeUnit("2")
        let relOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [u2Related]),
            anchor: anchor,
            fetchers: UnitResolverFetchers(searchTMDB: { _, q in
                if q == "星环战记 2" {
                    return .init([UnitSearchCandidate(media: .tv, id: "9202", title: "星环战记 2", year: 2014, genreIDs: [16])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            })
        )
        if case .relatedTV(_, let id, _, _, _, _, _, _) = relOut.resolved[u2Related.key] {
            #expect(id == "9202")
        } else {
            Issue.record("Expected 2/ to resolve to relatedTV when TMDB has `<anchor> 2`")
        }

        // 2. `Ⅱ/` with NO `<anchor> 2` on TMDB -> falls back to `.anchorSeason(2)` + writes `unit_role="season:2", anchor_key="星环战记|2012"` + Home folds it into anchor!
        let dir = try makeTempDir062("flayer-a2-season")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: dbURL)
        let store = try #require(library.artworkStore)
        let uRoman2 = makeUnit("Ⅱ")
        let gen = store.currentGeneration
        let seasonOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uRoman2]),
            anchor: anchor,
            fetchers: UnitResolverFetchers(
                searchTMDB: { _, _ in .init([], didSendRequest: true) },
                writeCache: { rec in try? store.saveOnlineMatch(rec, ifGeneration: gen) }
            )
        )
        #expect(seasonOut.resolved[uRoman2.key] == .anchorSeason(2))
        let cachedSeason = try #require(store.onlineMatch(forKey: uRoman2.compositeKey, kind: "series"))
        #expect(cachedSeason.unitRole == "season:2" && cachedSeason.anchorKey == "星环战记|2012")

        // Verify Home folds `星环战记Ⅱ` into `星环战记|2012` via `unit_role="season:2", anchor_key`!
        let s1URL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2012）星环战记/S01/01.mkv")
        let r2URL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2012）星环战记/Ⅱ/01.mkv")
        for url in [s1URL, r2URL] {
            let src = MediaSource(url: url, kind: .file, title: url.lastPathComponent)
            _ = library.setWatched([src], watched: false, persistHistory: true)
            library.saveResumePosition(source: src, seconds: 100, duration: 1440)
            let mid = try #require(library.item(for: url)?.id)
            try store.saveIdentity(MediaIdentityRecord(mediaID: mid, parsed: MediaTitleParser.parse(url: url)))
        }
        let reader = HomeLibraryReader(databaseURL: dbURL)
        defer { reader.close() }
        let home = HomeModelBuilder(fileExists: { _ in true }).build(rows: reader.rows())
        let folded = try #require(home.title(forKey: "星环战记|2012"))
        #expect(home.allTitles.count == 1, "Home folds numeric-unit season composite key into anchor")
        #expect(folded.items.count == 2)
        #expect(folded.displayTitle == "星环战记")
        #expect(home.title(forKey: uRoman2.compositeKey)?.key == "星环战记|2012")

        // 3. `0/` NEVER becomes season 0 automatically even when anchor lists Season 0!
        let u0 = makeUnit("0")
        let zeroOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [u0]),
            anchor: anchor,
            fetchers: UnitResolverFetchers(searchTMDB: { _, _ in .init([], didSendRequest: true) })
        )
        #expect(zeroOut.resolved[u0.key] == .unmatched)
    }

    @Test @MainActor func a3RoleWordsBangumiRelationsSeason0FallbackLiveActionAndFilmCollection() async throws {
        // Normalization of Traditional/Simplified/width-folded role words
        #expect(UnitRoleWord.classify("前傳") == .prequel)
        #expect(UnitRoleWord.classify("續集") == .sequel)
        #expect(UnitRoleWord.classify("外傳") == .sideStory)
        #expect(UnitRoleWord.classify("總集篇") == .recap)
        #expect(UnitRoleWord.classify("番外篇") == .specials)
        #expect(UnitRoleWord.classify("ＯＶＡ") == .specials)

        let animeAnchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "星环战记|2012", folderTitle: "星环战记", folderYear: 2012,
            tmdbTitle: "星环战记", tmdbYear: 2012, genreIDs: [16]
        )
        func makeRoleUnit(_ name: String, classification: TitleDetailUnitClassification = .episodeLike) -> TitleDetailDiscoveredUnit {
            let files = (1...3).map { n in
                TitleDetailFile(id: Int64(n), url: URL(fileURLWithPath: "/v/（2012）星环战记/\(name)/0\(n).mkv"), title: "0\(n).mkv", episode: n, duration: 1440)
            }
            let id = MediaTitleParser.unitCompositeIdentity(enclosingTitle: "星环战记", enclosingYear: 2012, subfolderName: name)!
            return TitleDetailDiscoveredUnit(
                key: id.unitTitle, folderName: id.unitTitle, folderURL: files[0].url.deletingLastPathComponent(),
                isWeakUnit: false, compositeTitle: id.compositeTitle, compositeKey: id.compositeKey,
                anchorTitle: "星环战记", anchorYear: 2012, roleWord: id.roleWord, files: files, classification: classification
            )
        }

        let relations: [BangumiRelatedSubject] = [
            BangumiRelatedSubject(id: 4001, type: 2, name: "Star Ring Zero", nameCN: "星环战记：序章", relation: "前传", year: 2010, posterURL: URL(string: "https://lain.bgm.tv/pic/cover/l/pre.jpg")),
            BangumiRelatedSubject(id: 4002, type: 2, name: "Star Ring Next", nameCN: "星环战记：续篇", relation: "续集", year: 2015, posterURL: URL(string: "https://lain.bgm.tv/pic/cover/l/seq.jpg")),
            BangumiRelatedSubject(id: 4003, type: 2, name: "Star Ring Side A", nameCN: "星环外传甲", relation: "番外篇", year: 2013, posterURL: URL(string: "https://lain.bgm.tv/pic/cover/l/sa.jpg")),
            BangumiRelatedSubject(id: 4004, type: 2, name: "Star Ring Side B", nameCN: "星环外传乙", relation: "衍生", year: 2014, posterURL: URL(string: "https://lain.bgm.tv/pic/cover/l/sb.jpg")),
        ]

        // 1. Prequel (1 match, found on TMDB), Sequel (1 match, absent on TMDB -> Bangumi fallback),
        //    Side Story (2 matches -> unmatched + suggestedCandidates listed first in HomeMatchModel),
        //    Recap (0 matches -> unmatched), and budget respected!
        let uPre = makeRoleUnit("前传")
        let uSeq = makeRoleUnit("后传")
        let uSide = makeRoleUnit("外传")
        let uRecap = makeRoleUnit("总集篇", classification: .filmLike)
        let budget = UnitResolutionBudget(pageLimit: 8)
        let fetchers = UnitResolverFetchers(
            searchTMDB: { media, query in
                if media == .tv && query == "星环战记：序章" {
                    return .init([UnitSearchCandidate(media: .tv, id: "9501", title: "星环战记：序章", year: 2010, genreIDs: [16])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            },
            findBangumiAnchor: { _, _ in .init(BangumiAnchorSubject(id: "3000", title: "星环战记", year: 2012), didSendRequest: true) },
            fetchBangumiRelations: { _ in .init(relations, didSendRequest: true) }
        )
        let roleOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uPre, uSeq, uSide, uRecap]),
            anchor: animeAnchor,
            fetchers: fetchers,
            budget: budget
        )
        if case .relatedTV(let prov, let id, let title, _, _, _, _, _) = roleOut.resolved[uPre.key] {
            #expect(prov == "tmdb" && id == "9501" && title == "星环战记：序章")
        } else {
            Issue.record("Expected 前传 to resolve to TMDB TV 9501")
        }
        if case .relatedTV(let prov, let id, let title, _, _, _, _, _) = roleOut.resolved[uSeq.key] {
            #expect(prov == "bangumi" && id == "4002" && title == "星环战记：续篇")
        } else {
            Issue.record("Expected 后传 to fall back to Bangumi subject 4002 when absent on TMDB")
        }
        #expect(roleOut.resolved[uSide.key] == .unmatched)
        let suggested = roleOut.suggestedCandidates[uSide.key] ?? []
        #expect(suggested.map(\.providerID) == ["4003", "4004"])
        #expect(roleOut.resolved[uRecap.key] == .unmatched)
        #expect(budget.requestsSent <= 8)
        for (_, count) in budget.requestsByUnit {
            #expect(count <= SeriesUnitResolver.maxRequestsPerRoleUnit)
        }

        // Verify HomeMatchModel lists suggestedCandidates first in `匹配…`!
        let matchModel = HomeMatchModel(
            title: uSide.folderName, year: nil, kind: .anime, phase: .idle,
            suggestedCandidates: suggested,
            backend: .init(
                search: { _, _, _ in ArtworkCandidateSearch(state: .searched, candidates: [], failedServices: []) },
                poster: { _ in nil },
                choose: { _ in .success(()) },
                turnOnMatching: {}
            )
        )
        #expect(matchModel.candidates.map(\.providerID) == ["4003", "4004"])

        // 2. `番外/` holds off before Season 0 is checked; stays in Specials when Season 0 matches;
        //    falls through to Bangumi side-story when Season 0 has been checked and matched 0 files!
        let uSpecialSide = makeRoleUnit("番外")
        let beforeCheck = SeriesUnitResolver.resolveOffline(
            units: [uSpecialSide], anchor: animeAnchor,
            placementsByPath: [:], artworkRecords: [:], onlineMatchCache: [:],
            movieCandidates: [], movieDetails: [:], season0Episodes: [],
            season0Checked: false,
            seriesMedianEpisodeSeconds: 1440
        )
        #expect(beforeCheck.needsCompositeSearch.isEmpty)
        let matchedSeason0 = SeriesUnitResolver.resolveOffline(
            units: [uSpecialSide], anchor: animeAnchor,
            placementsByPath: [:], artworkRecords: [:], onlineMatchCache: [:],
            movieCandidates: [], movieDetails: [:], season0Episodes: [],
            season0Checked: true,
            matchedSpecialsPaths: [TitleDetailFolderDiscoverer.normalizedPath(for: uSpecialSide.files[0].url)],
            seriesMedianEpisodeSeconds: 1440
        )
        #expect(matchedSeason0.needsCompositeSearch.isEmpty)
        let offlineSpecial = SeriesUnitResolver.resolveOffline(
            units: [uSpecialSide], anchor: animeAnchor,
            placementsByPath: [:], artworkRecords: [:], onlineMatchCache: [:],
            movieCandidates: [], movieDetails: [:], season0Episodes: [],
            season0Checked: true, matchedSpecialsPaths: [],
            seriesMedianEpisodeSeconds: 1440
        )
        #expect(offlineSpecial.needsCompositeSearch.map(\.key) == [uSpecialSide.key])
        let oneSideFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in .init([], didSendRequest: true) },
            findBangumiAnchor: { _, _ in .init(BangumiAnchorSubject(id: "3000", title: "星环战记", year: 2012), didSendRequest: true) },
            fetchBangumiRelations: { _ in .init([relations[2]], didSendRequest: true) }
        )
        let specialOut = await SeriesUnitResolver.resolveOnline(
            offline: offlineSpecial,
            anchor: animeAnchor,
            fetchers: oneSideFetchers
        )
        if case .relatedTV(let prov, let id, _, _, _, _, _, _) = specialOut.resolved[uSpecialSide.key] {
            #expect(prov == "bangumi" && id == "4003")
        } else {
            Issue.record("Expected 番外/ with 0 Season 0 matches to fall through to Bangumi side-story")
        }

        // 3. Live-action anchor with `前传/` stays unmatched and makes ZERO Bangumi/relation requests!
        let liveAnchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "冬港探案|2015", folderTitle: "冬港探案", folderYear: 2015,
            tmdbTitle: "冬港探案", tmdbYear: 2015, genreIDs: [18, 80]
        )
        let uLivePre = makeRoleUnit("前传")
        let liveBudget = UnitResolutionBudget(pageLimit: 8)
        let liveOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uLivePre]),
            anchor: liveAnchor,
            fetchers: UnitResolverFetchers(
                searchTMDB: { _, _ in Issue.record("Live-action role word must not search TMDB"); return .init([], didSendRequest: true) },
                findBangumiAnchor: { _, _ in Issue.record("Live-action role word must not query Bangumi"); return .init(nil, didSendRequest: true) },
                fetchBangumiRelations: { _ in Issue.record("Live-action role word must not query Bangumi relations"); return .init([], didSendRequest: true) }
            ),
            budget: liveBudget
        )
        #expect(liveOut.resolved[uLivePre.key] == .unmatched)
        #expect(liveBudget.requestsSent == 0)

        // 4. Film anchor with `belongs_to_collection` joins collection parts under D2.4!
        let filmAnchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "冬港迷踪|2016", folderTitle: "冬港迷踪", folderYear: 2016,
            tmdbTitle: "冬港迷踪", tmdbYear: 2016, anchorMedia: .movie, provider: "tmdb", tmdbID: "6001",
            genreIDs: [18], collectionID: "500"
        )
        let fPart = TitleDetailFile(id: 50, url: URL(fileURLWithPath: "/v/（2016）冬港迷踪/终章/01.mkv"), title: "01.mkv", duration: 6000)
        let uFilmPart = TitleDetailDiscoveredUnit(
            key: "终章", folderName: "终章", folderURL: fPart.url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "冬港迷踪 终章", compositeKey: "冬港迷踪终章",
            anchorTitle: "冬港迷踪", anchorYear: 2016, roleWord: .sequel, files: [fPart], classification: .filmLike
        )
        let collOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uFilmPart]),
            anchor: filmAnchor,
            fetchers: UnitResolverFetchers(
                fetchCollectionParts: { cid in
                    #expect(cid == "500")
                    return .init([TMDBMovieCandidate(id: "6002", title: "冬港迷踪：终章", releaseDate: "2019-06-01")], didSendRequest: true)
                }
            )
        )
        if case .filmMovie(_, let id, _, _, _, _, _, _) = collOut.resolved[uFilmPart.key] {
            #expect(id == "6002")
        } else {
            Issue.record("Expected film anchor collection part 6002 to match under D2.4")
        }
    }

    @Test func a4NamedUnitOwnNameFallbackWithGenreYearAndBangumiExemption() async throws {
        let animeAnchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "星环战记|2012", folderTitle: "星环战记", folderYear: 2012,
            tmdbTitle: "星环战记", tmdbYear: 2012, genreIDs: [16]
        )
        func makeNamedUnit(_ name: String) -> TitleDetailDiscoveredUnit {
            let files = (1...3).map { n in
                TitleDetailFile(id: Int64(n), url: URL(fileURLWithPath: "/v/（2012）星环战记/\(name)/0\(n).mkv"), title: "0\(n).mkv", episode: n, duration: 1440)
            }
            return TitleDetailDiscoveredUnit(
                key: name, folderName: name, folderURL: files[0].url.deletingLastPathComponent(),
                isWeakUnit: false, compositeTitle: "星环战记 \(name)", compositeKey: "星环战记\(name)",
                anchorTitle: "星环战记", anchorYear: 2012, files: files, classification: .episodeLike
            )
        }

        // 1. Named unit (>= 3 CJK chars) misses composite search -> own-name search accepted with >= 0.85, genre 16, year >= anchorYear - 10.
        let uOk = makeNamedUnit("星尘航线")
        let okOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uOk]),
            anchor: animeAnchor,
            fetchers: UnitResolverFetchers(searchTMDB: { media, q in
                if media == .tv && q == "星尘航线" {
                    return .init([UnitSearchCandidate(media: .tv, id: "9601", title: "星尘航线", year: 2015, genreIDs: [16])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            })
        )
        if case .relatedTV(_, let id, _, _, _, _, _, _) = okOut.resolved[uOk.key] {
            #expect(id == "9601")
        } else {
            Issue.record("Expected A4 own-name fallback to accept 星尘航线 (9601)")
        }

        // 2. Wrong genre (live-action for anime anchor) rejected!
        let wrongGenreOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uOk]),
            anchor: animeAnchor,
            fetchers: UnitResolverFetchers(searchTMDB: { media, q in
                if media == .tv && q == "星尘航线" {
                    return .init([UnitSearchCandidate(media: .tv, id: "9602", title: "星尘航线", year: 2015, genreIDs: [18])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            })
        )
        #expect(wrongGenreOut.resolved[uOk.key] == .unmatched)

        // 3. Year < anchorYear - 10 (1998 < 2002) rejected WITHOUT Bangumi relation, accepted WITH loaded Bangumi relation!
        let tooOldOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uOk]),
            anchor: animeAnchor,
            fetchers: UnitResolverFetchers(searchTMDB: { media, q in
                if media == .tv && q == "星尘航线" {
                    return .init([UnitSearchCandidate(media: .tv, id: "9603", title: "星尘航线", year: 1998, genreIDs: [16])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            })
        )
        #expect(tooOldOut.resolved[uOk.key] == .unmatched)

        // With already-loaded Bangumi relations (loaded by an earlier role unit in the same batch), earlier year IS accepted!
        let uRoleLoader = makeNamedUnit("前传")
        let uRoleWithWord = TitleDetailDiscoveredUnit(
            key: uRoleLoader.key, folderName: uRoleLoader.folderName, folderURL: uRoleLoader.folderURL,
            isWeakUnit: false, compositeTitle: uRoleLoader.compositeTitle, compositeKey: uRoleLoader.compositeKey,
            anchorTitle: "星环战记", anchorYear: 2012, roleWord: .prequel, files: uRoleLoader.files, classification: .episodeLike
        )
        let exemptOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [uRoleWithWord, uOk]),
            anchor: animeAnchor,
            fetchers: UnitResolverFetchers(
                searchTMDB: { media, q in
                    if media == .tv && q == "星尘航线" {
                        return .init([UnitSearchCandidate(media: .tv, id: "9603", title: "星尘航线", year: 1998, genreIDs: [16])], didSendRequest: true)
                    }
                    return .init([], didSendRequest: true)
                },
                findBangumiAnchor: { _, _ in .init(BangumiAnchorSubject(id: "3000", title: "星环战记", year: 2012), didSendRequest: true) },
                fetchBangumiRelations: { _ in
                    .init([BangumiRelatedSubject(id: 4099, type: 2, name: "Stardust Line", nameCN: "星尘航线", relation: "衍生", year: 1998)], didSendRequest: true)
                }
            )
        )
        if case .relatedTV(_, let id, _, _, _, _, _, _) = exemptOut.resolved[uOk.key] {
            #expect(id == "9603")
        } else {
            Issue.record("Expected earlier year to be accepted when present in already-loaded Bangumi relations")
        }
    }

    // MARK: - Fix Round 2 Regression Tests (B1–B3, S2–S5, N1–N3, N5)

    @Test @MainActor func fix2B1WeakUnitLeavesAndUnknownClassificationUnitRole() async throws {
        // Part 1: Parser gives bare 1–3 digit leaves inside weak unit folders an episode number,
        // while bare counters inside named subfolders keep episode == nil (can be film parts).
        let weak2 = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/2/01.mkv")
        #expect(weak2.title == "时轨之门 2")
        #expect(weak2.year == nil)
        #expect(weak2.season == nil)
        #expect(weak2.episode == 1)
        #expect(weak2.kind == .episode)
        #expect(weak2.titleKey == "时轨之门2")

        let weak0 = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/ 0/01.mkv")
        #expect(weak0.title == "时轨之门 0" && weak0.episode == 1 && weak0.kind == .episode)
        let weakFullWidth = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/２/02.mkv")
        #expect(weakFullWidth.title == "时轨之门 2" && weakFullWidth.episode == 2 && weakFullWidth.kind == .episode)
        let weakRoman = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/Ⅱ/03.mkv")
        #expect(weakRoman.title == "时轨之门 II" && weakRoman.episode == 3 && weakRoman.kind == .episode)

        let namedFilm = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/雾港的回声/01.mkv")
        #expect(namedFilm.title == "时轨之门 雾港的回声" && namedFilm.episode == nil && namedFilm.kind == .movie)
        let namedWeb = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/静默星图的计算/01.mkv")
        #expect(namedWeb.title == "时轨之门 静默星图的计算" && namedWeb.episode == nil && namedWeb.kind == .movie)

        // Part 2: Home never writes `unit_role` from parser-inferred classification; media decides TV vs movie.
        let dir = try makeTempDir062("flayer-fix2-b1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let seriesRoot = dir.appendingPathComponent("动漫/（2011）时轨之门", isDirectory: true)
        let s01Dir = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let weak2Dir = seriesRoot.appendingPathComponent("2", isDirectory: true)
        let fogDir = seriesRoot.appendingPathComponent("雾港的回声", isDirectory: true)
        let webDir = seriesRoot.appendingPathComponent("静默星图的计算", isDirectory: true)
        for d in [s01Dir, weak2Dir, fogDir, webDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let s01File = s01Dir.appendingPathComponent("【S01】【01】【开端】.mkv")
        let w2Ep1 = weak2Dir.appendingPathComponent("01.mkv")
        let w2Ep2 = weak2Dir.appendingPathComponent("02.mkv")
        let fogFile = fogDir.appendingPathComponent("01.mkv")
        let webFiles = (1...4).map { webDir.appendingPathComponent("0\($0).mkv") }
        for f in [s01File, w2Ep1, w2Ep2, fogFile] + webFiles {
            try Data("v".utf8).write(to: f)
        }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        // Seed parent anchor match.
        _ = try store.store(
            fakeArt062, key: "时轨之门|2011", source: .online, provider: "tmdb", providerID: "9101",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门", matchedYear: 2011
        )
        let validPNG = DriveFakePictures.block(seed: "poster", width: 300, height: 450)
        let transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            if path == "/3/search/tv" && q == "时轨之门 2" {
                return jsonResponse062(["results": [["id": 9120, "name": "时轨之门 2", "first_air_date": "2016-04-01", "poster_path": "/g2.jpg", "genre_ids": [16]]]])
            }
            if path == "/3/search/movie" && q == "时轨之门 雾港的回声" {
                return jsonResponse062(["results": [["id": 7001, "title": "时轨之门：雾港的回声", "release_date": "2013-04-20", "poster_path": "/fog.jpg", "genre_ids": [16]]]])
            }
            if path == "/3/search/tv" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": [["id": 9105, "name": "时轨之门：静默星图的计算", "first_air_date": "2014-10-14", "poster_path": "/web.jpg", "genre_ids": [16]]]])
            }
            if path == "/3/tv/9101" {
                return jsonResponse062([
                    "id": 9101, "name": "时轨之门", "original_name": "Chrono Gate", "first_air_date": "2011-04-06",
                    "episode_run_time": [24], "genres": [["id": 16, "name": "动画"]],
                    "seasons": [["season_number": 1, "name": "第 1 季", "episode_count": 24, "air_date": "2011-04-06"]],
                    "credits": ["cast": [["id": 1, "order": 0, "name": "Caleb Mercer", "character": "Lead"]]]
                ])
            }
            return jsonResponse062(["results": []])
        }
        let now = Date()
        let clock = Fake062Clock(start: now)
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let resolver = ArtworkResolver(store: store, clock: { clock.now() })
        await resolver.setRecordsHistory(true)
        await resolver.applyOnline(online, switchOn: true)

        func insertAndRemember(_ url: URL, duration: Double) throws -> Int64 {
            let src = MediaSource(url: url, kind: .file, title: url.lastPathComponent)
            _ = library.setWatched([src], watched: false, persistHistory: true)
            library.saveResumePosition(source: src, seconds: 120, duration: duration)
            return try #require(library.item(for: url)?.id)
        }
        let s01ID = try insertAndRemember(s01File, duration: 1440)
        try store.saveIdentity(MediaIdentityRecord(mediaID: s01ID, parsed: MediaTitleParser.parse(url: s01File)))
        let w2ID1 = try insertAndRemember(w2Ep1, duration: 1440)
        let w2ID2 = try insertAndRemember(w2Ep2, duration: 1440)
        let fogID = try insertAndRemember(fogFile, duration: 5400)
        let webID = try insertAndRemember(webFiles[0], duration: 720)

        // Resolve each unit from Home (without listing the folders):
        _ = await resolver.resolve(seriesKey: "时轨之门2", items: [ArtworkItem(mediaID: w2ID1, url: w2Ep1), ArtworkItem(mediaID: w2ID2, url: w2Ep2)], force: false)
        _ = await resolver.resolve(seriesKey: "时轨之门雾港的回声", items: [ArtworkItem(mediaID: fogID, url: fogFile)], force: false)
        _ = await resolver.resolve(seriesKey: "时轨之门静默星图的计算", items: [ArtworkItem(mediaID: webID, url: webFiles[0])], force: false)

        // Verify Home wrote NO `unit_role` for any of them!
        #expect(store.onlineMatch(forKey: "时轨之门2", kind: "series")?.unitRole == nil)
        #expect(store.onlineMatch(forKey: "时轨之门雾港的回声", kind: "film")?.unitRole == nil)
        #expect(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film")?.unitRole == nil)

        // Check Home titles BEFORE opening the series page:
        let reader = HomeLibraryReader(databaseURL: dir.appendingPathComponent("library.sqlite"))
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let homeBefore = builder.build(rows: reader.rows())
        let parentBefore = try #require(homeBefore.allTitles.first(where: { $0.key == "时轨之门|2011" }))

        // 1. `2/01.mkv` + `2/02.mkv` with TV hit -> its own series tile, NOT in parent films.
        let sequelTile = try #require(homeBefore.allTitles.first(where: { $0.key == "时轨之门2" }))
        #expect(sequelTile.kind == .series)
        #expect(!parentBefore.memberFilms.contains(where: { $0.title.key == "时轨之门2" }))

        // 2. `雾港的回声/01.mkv` with movie hit -> folded as a film of the parent.
        #expect(parentBefore.memberFilms.contains(where: { $0.title.key == "时轨之门雾港的回声" }))

        // 3. `静默星图的计算/` matched to TV -> stays its own series tile BEFORE the series page writes `unit_role = "film"`.
        let webTileBefore = try #require(homeBefore.allTitles.first(where: { $0.key == "时轨之门静默星图的计算" }))
        #expect(webTileBefore.kind == .series)
        #expect(!parentBefore.memberFilms.contains(where: { $0.title.key == "时轨之门静默星图的计算" }))

        // Now open the series page for `（2011）时轨之门`: it lists `静默星图的计算/` (4×12 min -> filmLike)
        // and writes `unit_role = "film"` onto the shared cache row (without re-searching online!).
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = true
        let homeService = FlayerHomeService(
            library: library, preferences: prefs, online: online,
            builder: builder, isPassive: false,
            probeDuration: { url in
                if url.path.contains("静默星图的计算") { return 12 * 60 }
                return 24 * 60
            }
        )
        defer { homeService.model.reader.close() }
        let detailModel = TitleDetailModel(title: parentBefore, home: homeService)
        await detailModel.run()
        if let t = detailModel.localReloadTask { await t.value }
        if let t = detailModel.unitResolutionTask { await t.value }
        // Allow the off-main `persistKnownUnitRoles` task to complete deterministically.
        _ = await wait { store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film")?.unitRole == "film" }
        #expect(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film")?.unitRole == "film")

        // After the series page writes `unit_role = "film"`, Home folds `静默星图的计算/` into parent's films!
        let homeAfter = builder.build(rows: reader.rows())
        let parentAfter = try #require(homeAfter.allTitles.first(where: { $0.key == "时轨之门|2011" }))
        #expect(parentAfter.memberFilms.contains(where: { $0.title.key == "时轨之门静默星图的计算" }))
        #expect(!homeAfter.allTitles.contains(where: { $0.key == "时轨之门静默星图的计算" }))
    }

    @Test func fix2B2BudgetExhaustionAndProviderUnavailableDoNotPersistMiss() async throws {
        // 1. 4 film-like units with distinct folder anchor (`晴空物話` vs `晴空物语`) and page budget 8:
        // budget runs out before units finish all applicable tiers -> NO 30-day miss written for cut-off units.
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "晴空物話|2009", folderTitle: "晴空物話", folderYear: 2009,
            tmdbTitle: "晴空物语", tmdbYear: 2009, genreIDs: [16]
        )
        let units: [TitleDetailDiscoveredUnit] = ["剧场一章", "剧场二章", "剧场三章", "剧场四章"].enumerated().map { idx, name in
            let f = TitleDetailFile(id: Int64(idx + 1), url: URL(fileURLWithPath: "/v/（2009）晴空物話/\(name)/01.mkv"), title: "01.mkv", duration: 5400)
            return TitleDetailDiscoveredUnit(
                key: name, folderName: name, folderURL: f.url.deletingLastPathComponent(),
                isWeakUnit: false, compositeTitle: "晴空物話 \(name)", compositeKey: "晴空物話\(name)",
                anchorTitle: "晴空物話", anchorYear: 2009, files: [f], classification: .filmLike
            )
        }
        let writtenLock = NSLock()
        var writtenRecords: [OnlineMatchCacheRecord] = []
        let budget = UnitResolutionBudget(pageLimit: 8)
        let out = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: units),
            anchor: anchor,
            fetchers: UnitResolverFetchers(
                searchTMDB: { _, _ in .init([], didSendRequest: true) },
                writeCache: { rec in writtenLock.withLock { writtenRecords.append(rec) } }
            ),
            budget: budget
        )
        #expect(budget.requestsSent == 8)
        #expect(out.resolved.values.allSatisfy { $0 == .unmatched })
        let writtenMisses = writtenLock.withLock { writtenRecords.filter(\.isMiss) }
        #expect(writtenMisses.isEmpty, "Budget-cut units must NEVER persist 30-day misses; got \(writtenMisses.map(\.titleKey))")

        // 2. Role-word unit (`前传/`) when Bangumi is unavailable writes NO miss row.
        let roleFile = TitleDetailFile(id: 99, url: URL(fileURLWithPath: "/v/（2009）晴空物話/前传/01.mkv"), title: "01.mkv", episode: 1, duration: 1440)
        let roleUnit = TitleDetailDiscoveredUnit(
            key: "前传", folderName: "前传", folderURL: roleFile.url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "晴空物話 前传", compositeKey: "晴空物話前传",
            anchorTitle: "晴空物話", anchorYear: 2009, roleWord: .prequel, files: [roleFile], classification: .episodeLike
        )
        let roleWrittenLock = NSLock()
        var roleWritten: [OnlineMatchCacheRecord] = []
        let roleOut = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [roleUnit]),
            anchor: anchor,
            fetchers: UnitResolverFetchers(
                findBangumiAnchor: { _, _ in .init(nil, didSendRequest: false, providerUnavailable: true) },
                writeCache: { rec in roleWrittenLock.withLock { roleWritten.append(rec) } }
            )
        )
        #expect(roleOut.resolved[roleUnit.key] == .unmatched)
        #expect(roleWrittenLock.withLock { roleWritten }.isEmpty, "Role unit with Bangumi unavailable must not persist a miss")
    }

    @Test func fix2B3MatchCoalescerInteractiveWaiterDoesNotHangWhenBackgroundCancels() async throws {
        // Deterministic gated transport + gated promotion hook (ZERO sleeps!).
        final class SignalGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var released = false
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            func enterAndWait() async {
                let waitEnter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    entered = true
                    let w = enteredWaiter; enteredWaiter = nil
                    return w
                }
                waitEnter?.resume()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let already = lock.withLock { () -> Bool in
                        if released { return true }
                        releaseWaiter = cont
                        return false
                    }
                    if already { cont.resume() }
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let already = lock.withLock { () -> Bool in
                        if entered { return true }
                        enteredWaiter = cont
                        return false
                    }
                    if already { cont.resume() }
                }
            }

            func release() {
                let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    released = true
                    let waiter = releaseWaiter; releaseWaiter = nil
                    return waiter
                }
                w?.resume()
            }
        }

        let transportGate = SignalGate()
        let promoteGate = SignalGate()

        let transport = Stub062Transport { req in
            if req.url.path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            await transportGate.enterAndWait()
            return jsonResponse062(["results": [
                ["id": 9102, "name": "时轨之门 0", "first_air_date": "2018-04-12", "poster_path": "/g0.jpg", "genre_ids": [16]]
            ]])
        }
        let clock = Fake062Clock(start: Self.epoch)
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let tmdb = try #require(online.tmdbClient())
        await tmdb.setMatchPromotionHook { token, q in
            await promoteGate.enterAndWait()
            await q.promote(token: token)
        }

        let query = ArtworkQuery(title: "时轨之门 0", year: 2018, kind: .series)

        // 1. Background caller A starts the flight and enters the gated transport.
        let taskA = Task {
            try await ArtworkRequestLane.$current.withValue(.background) {
                try await tmdb.match(for: query)
            }
        }
        await transportGate.waitUntilEntered()

        // 2. Interactive caller B joins the same flight and is held inside `promote`.
        let taskB = Task {
            try await ArtworkRequestLane.$current.withValue(.interactive) {
                try await tmdb.match(for: query)
            }
        }
        await promoteGate.waitUntilEntered()

        // 3. Cancel caller A while caller B is held in promote — A must exit with CancellationError.
        taskA.cancel()
        do {
            _ = try await taskA.value
            Issue.record("Expected caller A to throw CancellationError")
        } catch is CancellationError {
            // expected
        }

        // 4. Release promote and transport — caller B MUST complete cleanly with the TMDB match (never hang!).
        promoteGate.release()
        transportGate.release()
        let matchB = try await taskB.value
        #expect(matchB?.providerID == "9102")
        #expect(matchB?.title == "时轨之门 0")
    }

    @Test func fix2S2A4OwnNameRunsAfterFullCompositeAllowance() async throws {
        // Film-like unit with distinct folder anchor (`晴空物話` vs `晴空物语`) uses all 3 composite requests
        // (`movie` primary, `movie` secondary, `tv` primary) -> A4 still gets its 1 own-name search and matches!
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "晴空物話|2009", folderTitle: "晴空物話", folderYear: 2009,
            tmdbTitle: "晴空物语", tmdbYear: 2009, genreIDs: [16]
        )
        let filmFile = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/（2009）晴空物話/星尘航线/01.mkv"), title: "01.mkv", duration: 5400)
        let unit = TitleDetailDiscoveredUnit(
            key: "星尘航线", folderName: "星尘航线", folderURL: filmFile.url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "晴空物話 星尘航线", compositeKey: "晴空物話星尘航线",
            anchorTitle: "晴空物話", anchorYear: 2009, files: [filmFile], classification: .filmLike
        )
        let queriesLock = NSLock()
        var queries: [(TMDBMediaType, String)] = []
        let budget = UnitResolutionBudget(pageLimit: 8)
        let out = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [unit]),
            anchor: anchor,
            fetchers: UnitResolverFetchers(searchTMDB: { media, q in
                queriesLock.withLock { queries.append((media, q)) }
                if media == .movie && q == "星尘航线" {
                    return .init([UnitSearchCandidate(media: .movie, id: "7701", title: "星尘航线", year: 2015, genreIDs: [16])], didSendRequest: true)
                }
                return .init([], didSendRequest: true)
            }),
            budget: budget
        )
        if case .filmMovie(_, let id, _, _, _, _, _, _) = out.resolved[unit.key] {
            #expect(id == "7701")
        } else {
            Issue.record("Expected A4 own-name search to match 7701 after full 3-request composite search; queries=\(queriesLock.withLock { queries })")
        }
        #expect(budget.requestsSent == 4)
    }

    @Test @MainActor func fix2S3DriveSeriesDetailDiscoversAndResolvesUnitsWithSharedCacheAndZeroQuarkFS() async throws {
        // Fake listing that distinguishes `listIfReady` (used by unit discovery) from `list` (used only by explicit folder open).
        final class TrackingDriveListing: DriveBrowserListing, @unchecked Sendable {
            let inner: FakeDriveListing
            private let lock = NSLock()
            private var readyCalls: [DriveFolderRef] = []
            private var directCalls: [DriveFolderRef] = []
            init(_ inner: FakeDriveListing) { self.inner = inner }
            var listIfReadyCount: Int { lock.withLock { readyCalls.count } }
            var listCount: Int { lock.withLock { directCalls.count } }
            func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] {
                lock.withLock { directCalls.append(folder) }
                return try await inner.list(folder)
            }
            func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
                lock.withLock { readyCalls.append(folder) }
                return try? await inner.list(folder)
            }
            func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
                inner.stableSource(for: entry, in: folder)
            }
        }

        let dir = try makeTempDir062("flayer-fix2-s3-drive")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)

        // Build Layout A tree on a fake remote drive (`webdav://nas.local/...`).
        let driveID = "fake-nas"
        let rootURL = URL(string: "https://nas.example.invalid/")!
        let animeURL = URL(string: "https://nas.example.invalid/anime/")!
        let seriesURL = URL(string: "https://nas.example.invalid/anime/chrono-2011/")!
        let s01URL = URL(string: "https://nas.example.invalid/anime/chrono-2011/S01/")!
        let zeroURL = URL(string: "https://nas.example.invalid/anime/chrono-2011/zero/")!
        let fogURL = URL(string: "https://nas.example.invalid/anime/chrono-2011/fog/")!
        let webURL = URL(string: "https://nas.example.invalid/anime/chrono-2011/web/")!

        let s01E1 = NetworkShareEntry(url: s01URL.appendingPathComponent("【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv"), name: "【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv", kind: .media, size: 1_500_000_000, modified: nil)
        let s01E2 = NetworkShareEntry(url: s01URL.appendingPathComponent("【S01】【02】【遭遇】【HEVC 3840×2160 FLAC】.mkv"), name: "【S01】【02】【遭遇】【HEVC 3840×2160 FLAC】.mkv", kind: .media, size: 1_500_000_000, modified: nil)
        let zeroEntries = (1...4).map { n in
            NetworkShareEntry(url: zeroURL.appendingPathComponent("【0\(n)】【回响\(n)】【HEVC】.mkv"), name: "【0\(n)】【回响\(n)】【HEVC】.mkv", kind: .media, size: 1_400_000_000, modified: nil)
        }
        let fogEntry = NetworkShareEntry(url: fogURL.appendingPathComponent("01.mkv"), name: "01.mkv", kind: .media, size: 5_200_000_000, modified: nil)
        let webEntries = (1...4).map { n in
            NetworkShareEntry(url: webURL.appendingPathComponent("0\(n).mkv"), name: "0\(n).mkv", kind: .media, size: 400_000_000, modified: nil)
        }

        let fakeListing = FakeDriveListing(folders: [
            rootURL: [NetworkShareEntry(url: animeURL, name: "动漫", kind: .folder, size: nil, modified: nil)],
            animeURL: [NetworkShareEntry(url: seriesURL, name: "（2011）时轨之门", kind: .folder, size: nil, modified: nil)],
            seriesURL: [
                NetworkShareEntry(url: s01URL, name: "S01", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: zeroURL, name: " 0", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: fogURL, name: "雾港的回声", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: webURL, name: "静默星图的计算", kind: .folder, size: nil, modified: nil),
            ],
            s01URL: [s01E1, s01E2],
            zeroURL: zeroEntries,
            fogURL: [fogEntry],
            webURL: webEntries,
        ])
        let trackingListing = TrackingDriveListing(fakeListing)

        let validPNG = DriveFakePictures.block(seed: "poster", width: 300, height: 450)
        let transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            if path == "/3/search/tv" && q == "时轨之门" {
                return jsonResponse062(["results": [["id": 9101, "name": "时轨之门", "original_name": "Chrono Gate", "first_air_date": "2011-04-06", "poster_path": "/gate.jpg", "genre_ids": [16]]]])
            }
            if path == "/3/tv/9101" {
                return jsonResponse062([
                    "id": 9101, "name": "时轨之门", "original_name": "Chrono Gate", "original_language": "ja",
                    "overview": "系列简介", "first_air_date": "2011-04-06", "episode_run_time": [24],
                    "genres": [["id": 16, "name": "动画"]],
                    "seasons": [["season_number": 1, "name": "第 1 季", "episode_count": 24, "air_date": "2011-04-06"]],
                    "credits": ["cast": [["id": 1, "order": 0, "name": "林知夏", "character": "观测者"]]]
                ])
            }
            if path == "/3/tv/9101/season/1" {
                return jsonResponse062([
                    "season_number": 1, "name": "第 1 季", "air_date": "2011-04-06",
                    "episodes": [
                        ["episode_number": 1, "name": "开端", "overview": "第一集简介。", "runtime": 24],
                        ["episode_number": 2, "name": "遭遇", "overview": "第二集简介。", "runtime": 24],
                    ]
                ])
            }
            if path == "/3/search/movie" && q == "时轨之门" {
                return jsonResponse062(["results": [
                    ["id": 7001, "title": "时轨之门：雾港的回声", "release_date": "2013-04-20", "overview": "剧场版简介。"],
                    ["id": 7002, "title": "时轨之门23β：边界上的回响", "release_date": "2015-12-02", "overview": "OVA简介。"],
                ]])
            }
            if path == "/3/movie/7001" {
                return jsonResponse062([
                    "id": 7001, "title": "时轨之门：雾港的回声", "original_title": "Chrono Gate Movie", "original_language": "ja",
                    "overview": "剧场版简介。", "release_date": "2013-04-20", "runtime": 90, "credits": ["cast": [], "crew": []]
                ])
            }
            if path == "/3/search/tv" && q == "时轨之门 0" {
                return jsonResponse062(["results": [
                    ["id": 9101, "name": "时轨之门", "first_air_date": "2011-04-06"],
                    ["id": 9102, "name": "时轨之门 0", "first_air_date": "2018-04-12", "overview": "续篇简介。"]
                ]])
            }
            if path == "/3/search/movie" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": []])
            }
            if path == "/3/search/tv" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": [
                    ["id": 9105, "name": "时轨之门：静默星图的计算", "first_air_date": "2014-10-14", "overview": "网络短篇简介。"]
                ]])
            }
            return jsonResponse062(["results": []])
        }

        let clock = Fake062Clock(start: Date())
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(
            online: online, artworkStore: store, language: { "zh-Hans" }, clock: { clock.now() }, policyProvider: { policy }
        )
        let services = DriveBrowserServices(
            listing: trackingListing,
            watch: FakeDriveWatchStore(),
            pictures: GeneratedOnlyDrivePictureService(),
            lookup: lookup
        )
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let state = NASBrowserState(environment: env, services: services)
        state.recordsHistory = { true }
        state.lookupPolicy = { policy }
        state.detailUnitDiscoverer = DriveDetailUnitDiscoverer(clock: { clock.now() })
        state.seedForSnapshot(
            selection: .drive(driveID),
            path: [
                NASBrowserState.Crumb(title: "网盘", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "动漫", target: .remote(RemoteDriveFolder(url: animeURL))),
                NASBrowserState.Crumb(title: "（2011）时轨之门", target: .remote(RemoteDriveFolder(url: seriesURL))),
                NASBrowserState.Crumb(title: "S01", target: .remote(RemoteDriveFolder(url: s01URL))),
            ],
            files: [s01E1, s01E2]
        )
        state.showDetail(s01E1)
        let binding = try #require(state.detail?.binding)

        // 1. Cold open of Layout A on the drive series page:
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let t = model.driveUnitDiscoveryTask { await t.value }
        if let t = model.movieCandidatesTask { await t.value }
        if let t = model.unitResolutionTask { await t.value }
        for task in model.movieDetailTasks.values { await task.value }

        #expect(trackingListing.listCount == 0, "Drive unit discovery must use listIfReady, never list")
        #expect(trackingListing.listIfReadyCount == 4, "Should list series root + 3 sibling unit folders")
        let driveHasZero = model.local.relatedSeries.contains { (g: TitleDetailRelatedSeries) in
            g.key == "0" && g.tmdbSeriesID == "9102" && g.episodes.count == 4
        }
        let driveHasFog = model.sortedFilms.contains { (f: TitleDetailMemberFilm) in
            f.unitFolderName == "雾港的回声" && f.lockedTMDBMovieID == "7001"
        }
        let driveHasWeb = model.sortedFilms.contains { (f: TitleDetailMemberFilm) in
            f.unitFolderName == "静默星图的计算" && f.lockedTMDBTVSeriesID == "9105" && f.files.count == 4
        }
        let driveHasOva = model.sortedFilms.contains { (f: TitleDetailMemberFilm) in
            f.lockedTMDBMovieID == "7002"
        }
        #expect(driveHasZero)
        #expect(driveHasFog)
        #expect(driveHasWeb)
        #expect(!driveHasOva)

        // Verify shared cache received all 3 unit matches with known series-page roles!
        #expect(store.onlineMatch(forKey: "时轨之门0", kind: "series")?.providerID == "9102")
        #expect(store.onlineMatch(forKey: "时轨之门0", kind: "series")?.unitRole == "series")
        #expect(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film")?.providerID == "9105")
        #expect(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film")?.unitRole == "film")

        let coldDriveAPIRequests: [String] = transport.recordedRequests
            .filter { $0.url.host == "api.themoviedb.org" }
            .map { req in
                let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value
                return q.map { "\(req.url.path)?query=\($0)" } ?? req.url.path
            }
        #expect(!coldDriveAPIRequests.contains(where: { $0.hasPrefix("/3/tv/9102") }))
        let apiWithoutConfig = coldDriveAPIRequests.filter { $0 != "/3/configuration" }
        #expect(apiWithoutConfig.count == 8, "Unexpected cold drive API requests (\(apiWithoutConfig.count)): \(apiWithoutConfig)")

        // 2. Re-open within 60 s -> 0 new listing calls AND 0 new TMDB requests!
        let requestsBeforeReopen = transport.recordedRequests.count
        let listCallsBeforeReopen = trackingListing.listIfReadyCount
        let model2 = TitleDetailModel(drive: binding)
        await model2.run()
        if let t = model2.driveUnitDiscoveryTask { await t.value }
        if let t = model2.movieCandidatesTask { await t.value }
        if let t = model2.unitResolutionTask { await t.value }
        #expect(trackingListing.listIfReadyCount == listCallsBeforeReopen, "60 s listing cache must serve reopen with 0 list calls")
        #expect(transport.recordedRequests.count == requestsBeforeReopen, "Shared cache must serve reopen with 0 network requests")
        let reopenHasZero = model2.local.relatedSeries.contains { $0.key == "0" && $0.tmdbSeriesID == "9102" }
        let reopenHasWeb = model2.sortedFilms.contains { $0.unitFolderName == "静默星图的计算" && $0.lockedTMDBTVSeriesID == "9105" }
        #expect(reopenHasZero)
        #expect(reopenHasWeb)
    }

    @Test func fix2S4A2NumericFallbackIgnoresFilmLikeUnits() async throws {
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "时轨之门|2011", folderTitle: "时轨之门", folderYear: 2011,
            tmdbTitle: "时轨之门", tmdbYear: 2011,
            tmdbSeasons: [
                TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", overview: nil, airDate: "2011-04-06", episodeCount: 24, poster: nil),
                TMDBSeasonSummary(seasonNumber: 2, name: "第 2 季", overview: nil, airDate: "2013-04-06", episodeCount: 24, poster: nil),
            ],
            genreIDs: [16]
        )
        // Single 100-minute file in `2/` -> classified `.filmLike`.
        let longFilm = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/v/（2011）时轨之门/2/01.mkv"), title: "01.mkv", duration: 100 * 60)
        let classification = TitleDetailFolderDiscoverer.classifyUnit(files: [longFilm], isWeakUnit: true, seriesMedianEpisodeSeconds: 24 * 60)
        #expect(classification == .filmLike)
        let unit = TitleDetailDiscoveredUnit(
            key: "2", folderName: "2", folderURL: longFilm.url.deletingLastPathComponent(),
            isWeakUnit: true, compositeTitle: "时轨之门 2", compositeKey: "时轨之门2",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [longFilm], classification: .filmLike
        )
        let out = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [unit]),
            anchor: anchor,
            fetchers: UnitResolverFetchers(searchTMDB: { _, _ in .init([], didSendRequest: true) })
        )
        #expect(out.resolved[unit.key] == .unmatched, "Film-like numeric unit must NEVER fall back to .anchorSeason(2)")
    }

    @Test @MainActor func fix2S5SaveOnlineMatchClearsUnitRoleAndAnchorKeyOnRewrite() throws {
        let dir = try makeTempDir062("flayer-fix2-s5")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let now = Date()

        let first = OnlineMatchCacheRecord(
            titleKey: "时轨之门2", kind: "series", provider: "tmdb", providerID: "9120",
            matchedTitle: "时轨之门 2", matchedYear: 2016,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "film", anchorKey: "时轨之门|2011", isMiss: false,
            fetchedAt: now, expiresAt: now.addingTimeInterval(3600)
        )
        try store.saveOnlineMatch(first)
        let readFirst = try #require(store.onlineMatch(forKey: "时轨之门2", kind: "series"))
        #expect(readFirst.unitRole == "film" && readFirst.anchorKey == "时轨之门|2011")

        // Rewrite with nil unitRole and nil anchorKey -> must clear old values, NOT keep stale COALESCE values.
        var cleared = first
        cleared.unitRole = nil
        cleared.anchorKey = nil
        try store.saveOnlineMatch(cleared)
        let readCleared = try #require(store.onlineMatch(forKey: "时轨之门2", kind: "series"))
        #expect(readCleared.unitRole == nil)
        #expect(readCleared.anchorKey == nil)

        // Write season role then rewrite as miss -> clears both columns.
        var seasonRec = first
        seasonRec.unitRole = "season:2"
        seasonRec.anchorKey = "时轨之门|2011"
        try store.saveOnlineMatch(seasonRec)
        try store.saveOnlineMatch(.miss(titleKey: "时轨之门2", kind: "series", now: now))
        let readMiss = try #require(store.onlineMatch(forKey: "时轨之门2", kind: "series"))
        #expect(readMiss.isMiss && readMiss.unitRole == nil && readMiss.anchorKey == nil)
    }

    @Test @MainActor func fix2N1OnlineConfigurationChangedWaitsForMigration() async throws {
        final class MigrationGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var enteredCont: CheckedContinuation<Void, Never>?
            private var released = false
            private var releaseCont: CheckedContinuation<Void, Never>?

            func enter() async {
                let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    entered = true
                    let out = enteredCont; enteredCont = nil
                    return out
                }
                c?.resume()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let done = lock.withLock { () -> Bool in
                        if released { return true }
                        releaseCont = cont
                        return false
                    }
                    if done { cont.resume() }
                }
            }
            func waitUntilEntered() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let done = lock.withLock { () -> Bool in
                        if entered { return true }
                        enteredCont = cont
                        return false
                    }
                    if done { cont.resume() }
                }
            }
            func release() {
                let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    released = true
                    let out = releaseCont; releaseCont = nil
                    return out
                }
                c?.resume()
            }
        }

        let dir = try makeTempDir062("flayer-fix2-n1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)

        // Seed a 0.6.1 row in ` 0/` with a user-locked artwork row under the old key `零点的回响`.
        let fileURL = dir.appendingPathComponent("动漫/（2011）时轨之门/ 0/【01】【零点的回响】【HEVC】.mkv")
        let src = MediaSource(url: fileURL, kind: .file, title: fileURL.lastPathComponent)
        _ = library.setWatched([src], watched: false, persistHistory: true)
        library.saveResumePosition(source: src, seconds: 60, duration: 1440)
        let mediaID = try #require(library.item(for: fileURL)?.id)
        var oldParsed = ParsedMediaTitle()
        oldParsed.title = "零点的回响"
        oldParsed.episode = 1
        oldParsed.kind = .episode
        try store.saveIdentity(MediaIdentityRecord(mediaID: mediaID, parsed: oldParsed))
        _ = try store.store(fakeArt062, key: "零点的回响", source: .online, provider: "tmdb", providerID: "9102", matchedTitle: "时轨之门 0", matchedYear: 2018)
        try store.lockMatch(key: "零点的回响", provider: "tmdb", providerID: "9102", contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门 0", matchedYear: 2018)

        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false
        let home = FlayerHomeService(
            library: library, preferences: prefs, online: nil,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false
        )
        defer { home.model.reader.close() }
        let gate = MigrationGate()
        home.onBeforeMigration = { await gate.enter() }
        home.start()
        await gate.waitUntilEntered()

        // Fire configuration change notification while migration is still running!
        let queriesBeforeNotify = home.model.reader.queryCount
        NotificationCenter.default.post(name: OnlinePosterSettingsModel.changedNotification, object: nil)
        await Task.yield()
        await Task.yield()
        #expect(home.model.reader.queryCount == queriesBeforeNotify, "onlineConfigurationChanged must NOT refresh Home before migration finishes")

        // Release migration and settle -> locked artwork row is migrated to `时轨之门0` and Home refreshes afterwards.
        gate.release()
        await home.settled()
        #expect(store.record(forKey: "时轨之门0")?.userLocked == true)
        #expect(store.record(forKey: "时轨之门0")?.providerID == "9102")
    }

    @Test func fix2N2A2AliasFoldRequiresExactAliasKey() {
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let row2012 = HomeMediaRow(
            mediaID: 1, url: URL(fileURLWithPath: "/v/星环战记 (2012)/S01/E01.mkv"),
            duration: 1440, lastPlayed: Self.epoch,
            identity: HomeIdentity(title: "星环战记", year: 2012, season: 1, episode: 1, kind: .episode, seriesKey: "星环战记|2012")
        )
        let row2024 = HomeMediaRow(
            mediaID: 2, url: URL(fileURLWithPath: "/v/星环战记 (2024)/S01/E01.mkv"),
            duration: 1440, lastPlayed: Self.epoch.addingTimeInterval(10),
            identity: HomeIdentity(title: "星环战记", year: 2024, season: 1, episode: 1, kind: .episode, seriesKey: "星环战记|2024")
        )
        let aliasRow = HomeMediaRow(
            mediaID: 3, url: URL(fileURLWithPath: "/v/（2012）星环战记/2/01.mkv"),
            duration: 1440, lastPlayed: Self.epoch.addingTimeInterval(20),
            identity: HomeIdentity(title: "星环战记 2", season: nil, episode: 1, kind: .episode, seriesKey: "星环战记2"),
            unitRole: "season:2",
            unitAnchorKey: "星环战记|2012"
        )

        // 1. With both 2012 and 2024 present, alias folds ONLY into exact key `星环战记|2012`.
        let both = builder.build(rows: [row2012, row2024, aliasRow])
        #expect(both.allTitles.count == 2)
        let g2012 = both.allTitles.first(where: { $0.key == "星环战记|2012" })
        let g2024 = both.allTitles.first(where: { $0.key == "星环战记|2024" })
        #expect(g2012?.items.count == 2)
        #expect(g2024?.items.count == 1)

        // 2. When ONLY the 2024 remake is on Home, a 2012 alias must NOT fold into the 2024 remake by base key!
        let remakeOnly = builder.build(rows: [row2024, aliasRow])
        #expect(remakeOnly.allTitles.count == 2)
        #expect(remakeOnly.allTitles.first(where: { $0.key == "星环战记|2024" })?.items.count == 1)
        #expect(remakeOnly.allTitles.first(where: { $0.key == "星环战记2" })?.items.count == 1)
    }

    @Test @MainActor func fix2N3LiveFetchersReportRealRequestsAndChargeBudgetOnlyWhenSent() async throws {
        let dir = try makeTempDir062("flayer-fix2-n3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let gen = store.currentGeneration

        // Pre-populate cached anchor seasons so `fetchAnchorSeasons` hits cache without sending HTTP.
        let now = Date()
        let cachedTV = TMDBTitleDetails(
            title: "时轨之门",
            seasons: [TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", overview: nil, airDate: "2011-04-06", episodeCount: 24, poster: nil)]
        )
        let entry = TitleDetailCache.Entry(value: cachedTV, expiresAt: now.addingTimeInterval(3600))
        store.detailCache.write(try JSONEncoder().encode(entry), key: "tv/9101/zh-CN", extension: "json", generation: gen)

        let transport = Stub062Transport { _ in
            Issue.record("No HTTP request should be sent for cached or skipped live fetcher calls")
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock(start: now)
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let tmdb = try #require(online.tmdbClient())

        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdb, bangumi: nil, store: store, language: "zh-Hans", generation: gen,
            persistHistory: true, isAllowed: { true }, now: { now }
        )
        let budget = UnitResolutionBudget(pageLimit: 8)

        // 1. Skipped `searchTMDB` (bare numeric query rejected before HTTP) -> `didSendRequest == false`, 0 budget charged.
        let searchRes = try await fetchers.searchTMDB(.tv, "01")
        #expect(!searchRes.didSendRequest)
        budget.record(unitKey: "0", didSendRequest: searchRes.didSendRequest)
        #expect(budget.requestsSent == 0)

        // 2. Cached `fetchAnchorSeasons` -> `didSendRequest == false`, 0 budget charged.
        let seasonsRes = try await fetchers.fetchAnchorSeasons("9101")
        #expect(seasonsRes.value.count == 1)
        #expect(!seasonsRes.didSendRequest)
        budget.record(unitKey: "2", didSendRequest: seasonsRes.didSendRequest)
        #expect(budget.requestsSent == 0)

        // 3. `ArtworkProducer` with a composite resolver that sends 0 HTTP requests reports `networkRequests == 0`.
        let prepared = try #require(await ArtworkIdentifier.prepare(items: [
            ArtworkItem(url: URL(fileURLWithPath: "/v/（2011）时轨之门/ 0/【01】【零点的回响】.mkv"))
        ]))
        let producer = ArtworkProducer(providers: [tmdb], onlineEnabled: true, sampleFrames: false)
        let prodResult = await producer.produce(
            prepared, existing: nil, force: false, skipOnline: false, now: now,
            allowFrameSampling: false, retryFrames: false,
            resolveCompositeUnit: { ArtworkProducer.CompositeUnitOnlineResult.miss },
            remoteFrame: { _ in nil as PosterFrameOutcome? }, playbackFrame: { nil as RGBFrame? }
        )
        #expect(prodResult.report.networkRequests == 0)
        #expect(prodResult.report.httpRequests == 0)
    }

    @Test @MainActor func fix2N5EmptyTitleFileWithEpisodeTitleShowsEpisodeTitleAndNeverGoesOnline() async throws {
        let u1 = URL(fileURLWithPath: "/Volumes/Drive/Downloads/【01】【标题】【1080P】.mkv")
        let u2 = URL(fileURLWithPath: "/Volumes/Drive/Other/【02】【标题】【1080P】.mkv")
        let p1 = MediaTitleParser.parse(url: u1)
        #expect(p1.title.isEmpty && p1.episode == 1 && p1.episodeTitle == "标题")

        // HomeModelBuilder shows `标题`, keeps distinct `untitled-<hash>` keys (files don't collapse).
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let rows = [
            HomeMediaRow(mediaID: 1, url: u1, duration: 1440, lastPlayed: Self.epoch),
            HomeMediaRow(mediaID: 2, url: u2, duration: 1440, lastPlayed: Self.epoch.addingTimeInterval(10)),
        ]
        let home = builder.build(rows: rows)
        #expect(home.allTitles.count == 2)
        for t in home.allTitles {
            #expect(t.displayTitle == "标题")
            #expect(t.key.hasPrefix("untitled-"))
        }
        #expect(home.allTitles[0].key != home.allTitles[1].key)

        // ArtworkIdentifier + ArtworkResolver keep `untitled-<hash>` key, display `标题`, and send NOTHING online.
        let prep1 = try #require(await ArtworkIdentifier.prepare(items: [ArtworkItem(mediaID: 1, url: u1)]))
        let prep2 = try #require(await ArtworkIdentifier.prepare(items: [ArtworkItem(mediaID: 2, url: u2)]))
        #expect(prep1.displayTitle == "标题")
        #expect(prep1.key.hasPrefix("untitled-"))
        #expect(prep1.key != prep2.key)
        #expect(!prep1.isOnlineEligible)

        let dir = try makeTempDir062("flayer-fix2-n5")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let transport = Stub062Transport { req in
            Issue.record("Empty-title file must NEVER send any online request: \(req.url.absoluteString)")
            return jsonResponse062(["results": []])
        }
        let online = OnlineArtworkService(
            transport: transport, clock: Fake062Clock(start: Self.epoch),
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let resolver = ArtworkResolver(store: store, clock: { Self.epoch })
        await resolver.setRecordsHistory(true)
        await resolver.applyOnline(online, switchOn: true)
        let outcome = await resolver.resolve(seriesKey: prep1.key, items: [ArtworkItem(mediaID: 1, url: u1)], force: false)
        #expect(outcome.displayTitle == "标题")
        #expect(outcome.key.hasPrefix("untitled-"))
        #expect(transport.recordedRequests.isEmpty)
    }

    // MARK: - Fix Round 3 Regression Tests (B1, S1–S4, N1–N3, N5, Render Surface)

    @Test @MainActor func fix3B1DriveUnverifiedRootDiscoversNothingWhileVerifiedLayoutAStillWorks() async throws {
        final class TrackingListing: DriveBrowserListing, @unchecked Sendable {
            let inner: FakeDriveListing
            private let lock = NSLock()
            private var readyCalls: [DriveFolderRef] = []
            private var directCalls: [DriveFolderRef] = []
            init(_ inner: FakeDriveListing) { self.inner = inner }
            var listIfReadyCount: Int { lock.withLock { readyCalls.count } }
            var listCount: Int { lock.withLock { directCalls.count } }
            func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] {
                lock.withLock { directCalls.append(folder) }
                return try await inner.list(folder)
            }
            func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
                lock.withLock { readyCalls.append(folder) }
                return try? await inner.list(folder)
            }
            func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
                inner.stableSource(for: entry, in: folder)
            }
        }

        let dir = try makeTempDir062("flayer-fix3-b1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)

        let driveID = "fake-nas"
        let rootURL = URL(string: "https://nas.example.invalid/")!
        let favURL = URL(string: "https://nas.example.invalid/favorites/")!
        let chronoURL = URL(string: "https://nas.example.invalid/favorites/chrono/")!
        let skyURL = URL(string: "https://nas.example.invalid/favorites/sky/")!

        let loose1 = NetworkShareEntry(url: favURL.appendingPathComponent("[Group] 星环战记 - 01.mkv"), name: "[Group] 星环战记 - 01.mkv", kind: .media, size: 1_200_000_000, modified: nil)
        let loose2 = NetworkShareEntry(url: favURL.appendingPathComponent("[Group] 星环战记 - 02.mkv"), name: "[Group] 星环战记 - 02.mkv", kind: .media, size: 1_200_000_000, modified: nil)
        let chronoEps = (1...12).map { n in
            NetworkShareEntry(url: chronoURL.appendingPathComponent(String(format: "%02d.mkv", n)), name: String(format: "%02d.mkv", n), kind: .media, size: 1_400_000_000, modified: nil)
        }
        let skyEp = NetworkShareEntry(url: skyURL.appendingPathComponent("01.mkv"), name: "01.mkv", kind: .media, size: 1_400_000_000, modified: nil)

        let fakeListing = FakeDriveListing(folders: [
            rootURL: [NetworkShareEntry(url: favURL, name: "我的收藏", kind: .folder, size: nil, modified: nil)],
            favURL: [
                loose1, loose2,
                NetworkShareEntry(url: chronoURL, name: "时轨之门", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: skyURL, name: "晴空物話", kind: .folder, size: nil, modified: nil),
            ],
            chronoURL: chronoEps,
            skyURL: [skyEp],
        ])
        let tracking = TrackingListing(fakeListing)

        let validPNG = DriveFakePictures.block(seed: "star-poster", width: 300, height: 450)
        let transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            if path == "/3/search/tv" && q == "星环战记" {
                return jsonResponse062(["results": [["id": 9200, "name": "星环战记", "first_air_date": "2012-04-01", "poster_path": "/star.jpg", "genre_ids": [16]]]])
            }
            if path == "/3/tv/9200" {
                return jsonResponse062([
                    "id": 9200, "name": "星环战记", "original_name": "Star Ring", "original_language": "ja",
                    "overview": "星环简介", "first_air_date": "2012-04-01", "episode_run_time": [24],
                    "genres": [["id": 16, "name": "动画"]],
                    "seasons": [["season_number": 1, "name": "第 1 季", "episode_count": 12, "air_date": "2012-04-01"]],
                    "credits": ["cast": [["id": 1, "order": 0, "name": "林知夏", "character": "领航员"]]]
                ])
            }
            if path == "/3/tv/9200/season/1" {
                return jsonResponse062(["season_number": 1, "episodes": [["episode_number": 1, "name": "启程", "overview": "首集。"]]])
            }
            // Any search for `时轨之门`, `晴空物話`, or `我的收藏` is a B1 violation!
            Issue.record("B1 violation: unexpected search under unverified root 我的收藏/: \(path)?query=\(q)")
            return jsonResponse062(["results": []])
        }

        let clock = Fake062Clock(start: Date())
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: store, language: { "zh-Hans" }, clock: { clock.now() }, policyProvider: { policy })
        let services = DriveBrowserServices(listing: tracking, watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: lookup)
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )

        // 1. Loose series files inside `我的收藏/` alongside other shows' subfolders -> 0 units, 0 extra rows, 0 subfolder listings, 0 unit searches, 0 cache writes.
        let state = NASBrowserState(environment: env, services: services)
        state.recordsHistory = { true }
        state.lookupPolicy = { policy }
        state.detailUnitDiscoverer = DriveDetailUnitDiscoverer(clock: { clock.now() })
        state.seedForSnapshot(
            selection: .drive(driveID),
            path: [
                NASBrowserState.Crumb(title: "网盘", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "我的收藏", target: .remote(RemoteDriveFolder(url: favURL))),
            ],
            files: [
                loose1, loose2,
                NetworkShareEntry(url: chronoURL, name: "时轨之门", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: skyURL, name: "晴空物話", kind: .folder, size: nil, modified: nil),
            ]
        )
        state.showDetail(loose1)
        let binding = try #require(state.detail?.binding)
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let t = model.driveUnitDiscoveryTask { await t.value }
        if let t = model.movieCandidatesTask { await t.value }
        if let t = model.unitResolutionTask { await t.value }

        #expect(tracking.listCount == 0)
        #expect(tracking.listIfReadyCount == 0, "Unverified current-folder root must make zero listIfReady calls")
        #expect(model.local.discoveredUnits.isEmpty)
        #expect(model.local.relatedSeries.isEmpty)
        #expect(model.sortedFilms.isEmpty)
        #expect(model.local.files.count == 2)
        #expect(store.onlineMatch(forKey: "我的收藏时轨之门", kind: "series") == nil)
        #expect(store.onlineMatch(forKey: "我的收藏晴空物話", kind: "film") == nil)
        let queries = transport.recordedRequests.compactMap {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value
        }
        #expect(!queries.contains(where: { $0.contains("时轨之门") || $0.contains("晴空物話") || $0.contains("我的收藏") }))
        let apiCalls = transport.recordedRequests.filter { $0.url.host == "api.themoviedb.org" && $0.url.path != "/3/configuration" }
        #expect(apiCalls.count == 3, "Only exact 0.6.1 anchor lookup (search/tv + tv + season/1); 0 unit or movie-candidate calls")

        // 2. Single loose `[Group] 星环战记 - 01.mkv` alone in `我的收藏/` -> 0 units, 0 extra rows, 0 listIfReady, 0 TMDB requests total.
        let singleTransport = Stub062Transport { req in
            Issue.record("Single loose episode in 我的收藏/ should send 0 requests: \(req.url.absoluteString)")
            return jsonResponse062(["results": []])
        }
        let singleOnline = OnlineArtworkService(
            transport: singleTransport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let singleLookup = LiveDriveOnlineLookup(online: singleOnline, artworkStore: store, language: { "zh-Hans" }, clock: { clock.now() }, policyProvider: { policy })
        let singleState = NASBrowserState(environment: env, services: DriveBrowserServices(listing: tracking, watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: singleLookup))
        singleState.recordsHistory = { true }
        singleState.lookupPolicy = { policy }
        singleState.detailUnitDiscoverer = DriveDetailUnitDiscoverer(clock: { clock.now() })
        singleState.seedForSnapshot(
            selection: .drive(driveID),
            path: [
                NASBrowserState.Crumb(title: "网盘", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "我的收藏", target: .remote(RemoteDriveFolder(url: favURL))),
            ],
            files: [
                loose1,
                NetworkShareEntry(url: chronoURL, name: "时轨之门", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: skyURL, name: "晴空物話", kind: .folder, size: nil, modified: nil),
            ]
        )
        singleState.showDetail(loose1)
        let singleModel = TitleDetailModel(drive: try #require(singleState.detail?.binding))
        await singleModel.run()
        #expect(tracking.listIfReadyCount == 0)
        #expect(singleModel.local.discoveredUnits.isEmpty && singleModel.local.relatedSeries.isEmpty && singleModel.local.files.count == 1)
        #expect(singleTransport.recordedRequests.isEmpty)
    }

    @Test @MainActor func fix3S1DriveNoUnitSeasonPageMatches061AndCapsUnitsAndSeasonsAtTwelve() async throws {
        final class TrackingListing: DriveBrowserListing, @unchecked Sendable {
            let inner: FakeDriveListing
            private let lock = NSLock()
            private var readyCalls: [DriveFolderRef] = []
            init(_ inner: FakeDriveListing) { self.inner = inner }
            var listIfReadyCount: Int { lock.withLock { readyCalls.count } }
            var readyURLs: [URL] { lock.withLock { readyCalls.map(\.url) } }
            func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] { try await inner.list(folder) }
            func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
                lock.withLock { readyCalls.append(folder) }
                return try? await inner.list(folder)
            }
            func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
                inner.stableSource(for: entry, in: folder)
            }
        }

        let dir = try makeTempDir062("flayer-fix3-s1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )

        // 1. Season-folder layout (`Show (2011)/Season 1/Show S01E01.mkv`, sibling `Season 2/`, NO units) ->
        //    only 1 `listIfReady` call (the series root), Season 2 is NOT listed and NOT merged; exact 0.6.1 rows!
        let rootURL = URL(string: "https://nas.example.invalid/")!
        let showURL = URL(string: "https://nas.example.invalid/Show-2011/")!
        let s1URL = URL(string: "https://nas.example.invalid/Show-2011/Season-1/")!
        let s2URL = URL(string: "https://nas.example.invalid/Show-2011/Season-2/")!
        let s1e1 = NetworkShareEntry(url: s1URL.appendingPathComponent("Show S01E01.mkv"), name: "Show S01E01.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let s1e2 = NetworkShareEntry(url: s1URL.appendingPathComponent("Show S01E02.mkv"), name: "Show S01E02.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let s2e1 = NetworkShareEntry(url: s2URL.appendingPathComponent("Show S02E01.mkv"), name: "Show S02E01.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let s2e2 = NetworkShareEntry(url: s2URL.appendingPathComponent("Show S02E02.mkv"), name: "Show S02E02.mkv", kind: .media, size: 1_000_000_000, modified: nil)

        let noUnitListing = TrackingListing(FakeDriveListing(folders: [
            rootURL: [NetworkShareEntry(url: showURL, name: "Show (2011)", kind: .folder, size: nil, modified: nil)],
            showURL: [
                NetworkShareEntry(url: s1URL, name: "Season 1", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s2URL, name: "Season 2", kind: .folder, size: nil, modified: nil),
            ],
            s1URL: [s1e1, s1e2],
            s2URL: [s2e1, s2e2],
        ]))
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let validPNG = DriveFakePictures.block(seed: "show-poster", width: 300, height: 450)
        let s1Transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            if path == "/3/search/tv" && q == "Show" {
                return jsonResponse062(["results": [["id": 9300, "name": "Show", "first_air_date": "2011-05-01", "poster_path": "/show.jpg", "genre_ids": [18]]]])
            }
            if path == "/3/tv/9300" {
                return jsonResponse062([
                    "id": 9300, "name": "Show", "original_name": "Show", "original_language": "en",
                    "overview": "Show overview", "first_air_date": "2011-05-01", "episode_run_time": [45],
                    "genres": [["id": 18, "name": "Drama"]],
                    "seasons": [
                        ["season_number": 1, "name": "Season 1", "episode_count": 2, "air_date": "2011-05-01"],
                        ["season_number": 2, "name": "Season 2", "episode_count": 2, "air_date": "2012-05-01"],
                    ],
                    "credits": ["cast": [["id": 1, "order": 0, "name": "Caleb Mercer", "character": "Lead"]]]
                ])
            }
            if path == "/3/tv/9300/season/1" {
                return jsonResponse062(["season_number": 1, "episodes": [
                    ["episode_number": 1, "name": "Pilot", "overview": "First episode."],
                    ["episode_number": 2, "name": "Second", "overview": "Second episode."],
                ]])
            }
            Issue.record("Unexpected TMDB call on no-unit season page: \(path)?query=\(q)")
            return jsonResponse062(["results": []])
        }
        let s1Clock = Fake062Clock(start: Date())
        let s1Online = OnlineArtworkService(
            transport: s1Transport, clock: s1Clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let s1Policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let s1Lookup = LiveDriveOnlineLookup(online: s1Online, artworkStore: store, language: { "zh-Hans" }, clock: { s1Clock.now() }, policyProvider: { s1Policy })
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: noUnitListing, watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: s1Lookup)
        )
        state.recordsHistory = { true }
        state.lookupPolicy = { s1Policy }
        state.detailUnitDiscoverer = DriveDetailUnitDiscoverer()
        state.seedForSnapshot(
            selection: .drive("nas"),
            path: [
                NASBrowserState.Crumb(title: "NAS", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "Show (2011)", target: .remote(RemoteDriveFolder(url: showURL))),
                NASBrowserState.Crumb(title: "Season 1", target: .remote(RemoteDriveFolder(url: s1URL))),
            ],
            files: [s1e1, s1e2]
        )
        state.showDetail(s1e1)
        let binding = try #require(state.detail?.binding)
        let baseline061FileIDs = binding.local.files.map(\.id)
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let t = model.driveUnitDiscoveryTask { await t.value }

        #expect(noUnitListing.listIfReadyCount == 1, "No-unit season page lists only the root folder")
        #expect(noUnitListing.readyURLs == [showURL])
        #expect(model.local.files.map(\.id) == baseline061FileIDs, "Exact 0.6.1 Season 1 rows only")
        #expect(model.local.seasons.map(\.id) == [.numbered(1)])
        #expect(model.local.discoveredUnits.isEmpty)
        let s1APICalls = s1Transport.recordedRequests.filter { $0.url.host == "api.themoviedb.org" && $0.url.path != "/3/configuration" }
        #expect(s1APICalls.count == 3, "No-unit season page makes only 0.6.1 anchor lookup (3 TMDB API calls, 0 unit/movie searches)")

        // 2. Verified root with 15 unit folders + 15 sibling season folders -> caps unit folders at 12 and sibling seasons at 12!
        let bigShowURL = URL(string: "https://nas.example.invalid/BigShow/")!
        let bigS1URL = URL(string: "https://nas.example.invalid/BigShow/S01/")!
        var bigFolders: [URL: [NetworkShareEntry]] = [
            bigS1URL: [
                NetworkShareEntry(url: bigS1URL.appendingPathComponent("BigShow S01E01.mkv"), name: "BigShow S01E01.mkv", kind: .media, size: 1_000, modified: nil),
                NetworkShareEntry(url: bigS1URL.appendingPathComponent("BigShow S01E02.mkv"), name: "BigShow S01E02.mkv", kind: .media, size: 1_000, modified: nil),
            ],
        ]
        var bigRootChildren: [NetworkShareEntry] = [
            NetworkShareEntry(url: bigS1URL, name: "S01", kind: .folder, size: nil, modified: nil),
        ]
        for u in 1...15 {
            let uURL = URL(string: "https://nas.example.invalid/BigShow/unit-\(u)/")!
            bigRootChildren.append(NetworkShareEntry(url: uURL, name: "番外卷\(u)", kind: .folder, size: nil, modified: nil))
            bigFolders[uURL] = [NetworkShareEntry(url: uURL.appendingPathComponent("01.mkv"), name: "01.mkv", kind: .media, size: 5_000, modified: nil)]
        }
        for s in 2...16 {
            let sURL = URL(string: "https://nas.example.invalid/BigShow/S\(String(format: "%02d", s))/")!
            bigRootChildren.append(NetworkShareEntry(url: sURL, name: "S\(String(format: "%02d", s))", kind: .folder, size: nil, modified: nil))
            bigFolders[sURL] = [
                NetworkShareEntry(url: sURL.appendingPathComponent("BigShow S\(String(format: "%02d", s))E01.mkv"), name: "BigShow S\(String(format: "%02d", s))E01.mkv", kind: .media, size: 1_000, modified: nil),
            ]
        }
        bigFolders[bigShowURL] = bigRootChildren
        let cappedListing = TrackingListing(FakeDriveListing(folders: bigFolders))
        let discoverer = DriveDetailUnitDiscoverer()
        let bigResult = await discoverer.discoverUnits(
            seriesRoot: DriveFolderRef(source: .remote(driveID: "nas"), url: bigShowURL),
            seriesRootName: "BigShow",
            seriesRootAncestors: [],
            seriesTitleKey: "bigshow",
            currentFolder: DriveFolderRef(source: .remote(driveID: "nas"), url: bigS1URL),
            currentFolderEntries: bigFolders[bigS1URL] ?? [],
            seriesMedianEpisodeSeconds: 1440,
            listing: cappedListing,
            watch: FakeDriveWatchStore()
        )
        #expect(bigResult.units.count == 12, "Unit subfolders capped at 12 (D2.1)")
        #expect(bigResult.extraEpisodes.count == 12, "Sibling season folders capped at 12 (S1)")
        #expect(cappedListing.listIfReadyCount == 1 + 12 + 12, "1 root + 12 unit folders + 12 sibling season folders")
    }

    @Test @MainActor func fix3S2DriveDiscoveredQueuesAndWatchStateRefreshWithoutRelisting() async throws {
        final class TrackingListing: DriveBrowserListing, @unchecked Sendable {
            let inner: FakeDriveListing
            private let lock = NSLock()
            private var readyCalls = 0
            init(_ inner: FakeDriveListing) { self.inner = inner }
            var listIfReadyCount: Int { lock.withLock { readyCalls } }
            func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] { try await inner.list(folder) }
            func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
                lock.withLock { readyCalls += 1 }
                return try? await inner.list(folder)
            }
            func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
                inner.stableSource(for: entry, in: folder)
            }
        }
        final class FakePlayDrive: RemoteDriveProvider, @unchecked Sendable {
            let id = "nas-s2"
            let displayName = "NAS"
            let rootFolder = RemoteDriveFolder(url: URL(string: "https://nas.example.invalid/")!)
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
                MediaSource(url: entry.url, kind: .url, title: entry.name)
            }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.notConnectedToInternet) }
            func ownership(of url: URL) -> Int? { url.host == "nas.example.invalid" ? 1 : nil }
        }

        let dir = try makeTempDir062("flayer-fix3-s2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)

        let rootURL = URL(string: "https://nas.example.invalid/")!
        let seriesURL = URL(string: "https://nas.example.invalid/chrono-2011/")!
        let s01URL = URL(string: "https://nas.example.invalid/chrono-2011/S01/")!
        let s02URL = URL(string: "https://nas.example.invalid/chrono-2011/S02/")!
        let zeroURL = URL(string: "https://nas.example.invalid/chrono-2011/zero/")!
        let webURL = URL(string: "https://nas.example.invalid/chrono-2011/web/")!

        let s01Entries = (1...2).map { n in
            NetworkShareEntry(url: s01URL.appendingPathComponent("【S01】【0\(n)】【开端\(n)】.mkv"), name: "【S01】【0\(n)】【开端\(n)】.mkv", kind: .media, size: 1_500_000_000, modified: nil)
        }
        let s02Entries = (1...3).map { n in
            NetworkShareEntry(url: s02URL.appendingPathComponent("【S02】【0\(n)】【续章\(n)】.mkv"), name: "【S02】【0\(n)】【续章\(n)】.mkv", kind: .media, size: 1_500_000_000, modified: nil)
        }
        let zeroEntries = (1...12).map { n in
            NetworkShareEntry(url: zeroURL.appendingPathComponent(String(format: "【%02d】【回响%02d】.mkv", n, n)), name: String(format: "【%02d】【回响%02d】.mkv", n, n), kind: .media, size: 1_400_000_000, modified: nil)
        }
        let webEntries = (1...4).map { n in
            NetworkShareEntry(url: webURL.appendingPathComponent("0\(n).mkv"), name: "0\(n).mkv", kind: .media, size: 400_000_000, modified: nil)
        }

        // Seed shared cache so ` 0/` resolves to relatedTV 9102 and `静默星图的计算/` resolves to filmTV 9105 without network.
        let now = Date()
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门0", kind: "series", provider: "tmdb", providerID: "9102",
            matchedTitle: "时轨之门 0", matchedYear: 2018, contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "series", fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ))
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014, contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "film", fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ))

        let tracking = TrackingListing(FakeDriveListing(folders: [
            rootURL: [NetworkShareEntry(url: seriesURL, name: "（2011）时轨之门", kind: .folder, size: nil, modified: nil)],
            seriesURL: [
                NetworkShareEntry(url: s01URL, name: "S01", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s02URL, name: "S02", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: zeroURL, name: " 0", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: webURL, name: "静默星图的计算", kind: .folder, size: nil, modified: nil),
            ],
            s01URL: s01Entries,
            s02URL: s02Entries,
            zeroURL: zeroEntries,
            webURL: webEntries,
        ]))
        let watchStore = FakeDriveWatchStore()
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: false, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: nil, artworkStore: store, language: { "zh-Hans" }, clock: { now }, policyProvider: { policy })
        let services = DriveBrowserServices(listing: tracking, watch: watchStore, pictures: GeneratedOnlyDrivePictureService(), lookup: lookup)

        let playlist = PlaylistStore(fileURL: dir.appendingPathComponent("queue.json"))
        let playDrive = FakePlayDrive()
        var openedURLs: [URL] = []
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: playlist,
            open: { req in if case .url(let u) = req.source { openedURLs.append(u) } },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [playDrive] }
        )
        let state = NASBrowserState(environment: env, services: services)
        state.refreshDrives()
        state.recordsHistory = { true }
        state.lookupPolicy = { policy }
        state.detailUnitDiscoverer = DriveDetailUnitDiscoverer()
        state.seedForSnapshot(
            selection: .drive(playDrive.id),
            path: [
                NASBrowserState.Crumb(title: "NAS", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "（2011）时轨之门", target: .remote(RemoteDriveFolder(url: seriesURL))),
                NASBrowserState.Crumb(title: "S01", target: .remote(RemoteDriveFolder(url: s01URL))),
            ],
            files: s01Entries
        )
        state.showDetail(s01Entries[0])
        let binding = try #require(state.detail?.binding)
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let t = model.driveUnitDiscoveryTask { await t.value }

        let related0 = try #require(model.local.relatedSeries.first { $0.key == "0" })
        #expect(related0.episodes.count == 12)
        let webFilm = try #require(model.sortedFilms.first { $0.unitFolderName == "静默星图的计算" })
        #expect(webFilm.files.count == 4)
        let s02Group = try #require(model.local.seasons.first { $0.id == .numbered(2) })
        #expect(s02Group.episodes.count == 3)

        let coordinator = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: playlist,
            library: library
        )
        let session = FlayerSession(controller: coordinator)

        func waitUntil(_ condition: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(condition())
        }

        // Queue 1: playing episode 3 of related series `时轨之门 0` queues ONLY its 12 episodes in order, starting at episode 3.
        model.play(related0.episodes[2].playFromStartRequest, session: session)
        try await waitUntil { openedURLs.last == related0.episodes[2].url }
        #expect(playlist.items.map(\.url) == zeroEntries.map(\.url))
        #expect(playlist.currentItem?.url == zeroEntries[2].url)

        // Queue 2: playing part 1 of 4-part film unit `静默星图的计算` queues ONLY its 4 parts in order.
        model.play(webFilm.files[0].playFromStartRequest, session: session)
        try await waitUntil { openedURLs.last == webFilm.files[0].url }
        #expect(playlist.items.map(\.url) == webEntries.map(\.url))
        #expect(playlist.currentItem?.url == webEntries[0].url)

        // Queue 3: playing episode 2 of merged sibling season `S02` queues ONLY S02's 3 episodes in order.
        model.play(s02Group.episodes[1].playFromStartRequest, session: session)
        try await waitUntil { openedURLs.last == s02Group.episodes[1].url }
        #expect(playlist.items.map(\.url) == s02Entries.map(\.url))
        #expect(playlist.currentItem?.url == s02Entries[1].url)

        // Watch state refresh: mark and unmark related episode 1, film part 1, and S02 episode 1 -> updates locally with ZERO relisting!
        let listCallsBeforeMark = tracking.listIfReadyCount
        model.markWatched(fileID: related0.episodes[0].id, watched: true)
        try await waitUntil {
            model.local.relatedSeries.first(where: { $0.key == "0" })?.episodes.first?.watched == true
        }
        #expect(tracking.listIfReadyCount == listCallsBeforeMark, "Marking must NEVER re-list the drive")

        model.markWatched(fileID: related0.episodes[0].id, watched: false)
        try await waitUntil {
            model.local.relatedSeries.first(where: { $0.key == "0" })?.episodes.first?.watched == false
        }
        #expect(tracking.listIfReadyCount == listCallsBeforeMark, "Unmarking must NEVER re-list the drive")

        model.markWatched(fileID: webFilm.files[0].id, watched: true)
        try await waitUntil {
            model.sortedFilms.first(where: { $0.unitFolderName == "静默星图的计算" })?.files.first?.watched == true
        }
        model.markWatched(fileID: s02Group.episodes[0].id, watched: true)
        try await waitUntil {
            model.local.seasons.first(where: { $0.id == .numbered(2) })?.episodes.first?.watched == true
        }
        #expect(tracking.listIfReadyCount == listCallsBeforeMark)
    }

    @Test func fix3S3HomeIdentityBranchAppliesFilmUnitRoleAndManualPlacementStillWins() throws {
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let parentURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/S01/【S01】【01】【开端】.mkv")
        let weakFilmURL = URL(fileURLWithPath: "/Volumes/Drive/动漫/（2011）时轨之门/0/01.mkv")

        let parentRow = HomeMediaRow(
            mediaID: 1, url: parentURL, libraryTitle: "【S01】【01】【开端】.mkv", duration: 1440, lastPlayed: Self.epoch,
            identity: HomeIdentity(title: "时轨之门", year: 2011, season: 1, episode: 1, kind: .episode, seriesKey: "时轨之门|2011",
                                   matchedTitle: "时轨之门", matchedYear: 2011, artworkSource: .online, contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]))
        )
        // 1. Seeded `media_identity` with `kind = .episode` (from B1 weak-unit parser) + `unit_role = "film"`, movie media -> folds into parent's films!
        let weakWithIdentity = HomeMediaRow(
            mediaID: 2, url: weakFilmURL, libraryTitle: "01.mkv", duration: 6600, lastPlayed: Self.epoch.addingTimeInterval(10),
            identity: HomeIdentity(title: "时轨之门 0", year: nil, season: nil, episode: 1, kind: .episode, seriesKey: "时轨之门0",
                                   matchedTitle: "时轨之门 剧场版", matchedYear: 2013, artworkSource: .online, contentFacts: PosterContentFacts(media: .movie, genreIDs: [16])),
            unitRole: "film", unitContentMedia: .movie
        )
        let homeWithIdentity = builder.build(rows: [parentRow, weakWithIdentity])
        let parentA = try #require(homeWithIdentity.title(forKey: "时轨之门|2011"))
        #expect(parentA.memberFilms.contains(where: { $0.title.key == "时轨之门0" }), "Seeded episode identity with unit_role=film must fold into parent films")
        #expect(homeWithIdentity.allTitles.count == 1)

        // 2. Without identity row -> identical fold into parent's films.
        let weakWithoutIdentity = HomeMediaRow(
            mediaID: 2, url: weakFilmURL, libraryTitle: "01.mkv", duration: 6600, lastPlayed: Self.epoch.addingTimeInterval(10),
            identity: nil, unitRole: "film", unitContentMedia: .movie
        )
        let homeWithoutIdentity = builder.build(rows: [parentRow, weakWithoutIdentity])
        let parentB = try #require(homeWithoutIdentity.title(forKey: "时轨之门|2011"))
        #expect(parentB.memberFilms.contains(where: { $0.title.key == "时轨之门0" }))
        #expect(homeWithoutIdentity.allTitles.count == 1)

        // 3. Hand `media_placement` (`standalone` or `episode`) still wins over `unit_role = "film"`!
        var manualStandalone = weakWithIdentity
        manualStandalone.placement = MediaPlacementRecord(path: weakFilmURL.path, role: .standalone, seriesKey: nil, tmdbRef: nil, updatedAt: Self.epoch)
        let homeStandalone = builder.build(rows: [parentRow, manualStandalone])
        #expect(homeStandalone.title(forKey: "时轨之门|2011")?.memberFilms.isEmpty == true)
        #expect(homeStandalone.title(forKey: "时轨之门0")?.kind == HomeTitleKind.film)

        var manualEpisode = weakWithIdentity
        manualEpisode.placement = MediaPlacementRecord(path: weakFilmURL.path, role: .episode, seriesKey: "时轨之门0", tmdbRef: nil, updatedAt: Self.epoch)
        let homeEpisode = builder.build(rows: [parentRow, manualEpisode])
        #expect(homeEpisode.title(forKey: "时轨之门|2011")?.memberFilms.isEmpty == true)
        #expect(homeEpisode.title(forKey: "时轨之门0")?.kind == HomeTitleKind.series)
    }

    @Test @MainActor func fix3S4AndN1PreserveRoleOnUnknownWriterClearOnKnownWriterAndReplaceOriginalTitle() async throws {
        let dir = try makeTempDir062("flayer-fix3-s4-n1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let now = Date()

        // 1. Series page writes `静默星图的计算` with `unit_role = "film"`, `original_title = "Old Original"`, expired 1 hour ago.
        let expiredSeriesWrite = OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014, originalTitle: "Old Original",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "film", anchorKey: "时轨之门|2011", isMiss: false,
            fetchedAt: now.addingTimeInterval(-8 * 86_400),
            expiresAt: now.addingTimeInterval(-3600)
        )
        try store.saveOnlineMatch(expiredSeriesWrite)

        // 2. Home (`classificationKnown: false`, `preserveUnitRoleIfUnchangedProvider: true`) rewrites to the SAME TV ID 9105
        //    with `unitRole: nil` and `originalTitle: nil` -> keeps `unit_role = "film"` & `anchor_key`, while N1 clears `original_title`!
        let homeRewriteSame = OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014, originalTitle: nil,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: nil, anchorKey: nil, isMiss: false,
            fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        )
        try store.saveOnlineMatch(homeRewriteSame, preserveUnitRoleIfUnchangedProvider: true)
        let afterHomeSame = try #require(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film"))
        #expect(afterHomeSame.unitRole == "film", "S4: unknown-classification writer with unchanged provider+id preserves unit_role")
        #expect(afterHomeSame.anchorKey == "时轨之门|2011", "S4: unknown-classification writer with unchanged provider+id preserves anchor_key")
        #expect(afterHomeSame.originalTitle == nil, "N1: original_title must write excluded.original_title, not COALESCE stale value")

        // 3. Home rewrites to a DIFFERENT provider ID -> clears `unit_role` and `anchor_key` to nil!
        var homeRewriteDifferent = homeRewriteSame
        homeRewriteDifferent.providerID = "9999"
        homeRewriteDifferent.originalTitle = "Different Original"
        try store.saveOnlineMatch(homeRewriteDifferent, preserveUnitRoleIfUnchangedProvider: true)
        let afterHomeDiff = try #require(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film"))
        #expect(afterHomeDiff.unitRole == nil)
        #expect(afterHomeDiff.anchorKey == nil)
        #expect(afterHomeDiff.originalTitle == "Different Original")

        // 4. Re-seed `unit_role = "film"`, then series-page write (`preserveUnitRoleIfUnchangedProvider: false`) to a series clears `"film"`!
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014, originalTitle: "Chrono Web",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "film", anchorKey: "时轨之门|2011", isMiss: false,
            fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ))
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014, originalTitle: nil,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "series", anchorKey: nil, isMiss: false,
            fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ), preserveUnitRoleIfUnchangedProvider: false)
        let afterSeriesRewrite = try #require(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film"))
        #expect(afterSeriesRewrite.unitRole == "series")
        #expect(afterSeriesRewrite.anchorKey == nil)
        #expect(afterSeriesRewrite.originalTitle == nil)

        // 5. End-to-end Home `ArtworkResolver` (`classificationKnown: false`) vs series-page `UnitResolverFetchers.live` (`classificationKnown: true`):
        //    re-seed an expired series-page row (`unit_role = "film"`, TV 9105) and let Home resolve the expired unit -> keeps `unit_role = "film"`.
        let webFile = dir.appendingPathComponent("动漫/（2011）时轨之门/静默星图的计算/01.mkv")
        try FileManager.default.createDirectory(at: webFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("v".utf8).write(to: webFile)
        _ = try store.store(
            fakeArt062, key: "时轨之门|2011", source: .online, provider: "tmdb", providerID: "9101",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "时轨之门", matchedYear: 2011
        )
        try store.saveOnlineMatch(expiredSeriesWrite)
        let validPNG = DriveFakePictures.block(seed: "web-poster", width: 300, height: 450)
        let s4Transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            if path == "/3/search/tv" && q == "时轨之门 静默星图的计算" {
                return jsonResponse062(["results": [["id": 9105, "name": "时轨之门：静默星图的计算", "first_air_date": "2014-10-14", "poster_path": "/web.jpg", "genre_ids": [16]]]])
            }
            return jsonResponse062(["results": []])
        }
        let s4Clock = Fake062Clock(start: now)
        let s4Online = OnlineArtworkService(
            transport: s4Transport, clock: s4Clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let s4Resolver = ArtworkResolver(store: store, clock: { s4Clock.now() })
        await s4Resolver.setRecordsHistory(true)
        await s4Resolver.applyOnline(s4Online, switchOn: true)
        _ = await s4Resolver.resolve(seriesKey: "时轨之门静默星图的计算", items: [ArtworkItem(url: webFile)], force: false)
        let afterLiveHome = try #require(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film"))
        #expect(afterLiveHome.providerID == "9105")
        #expect(afterLiveHome.unitRole == "film", "End-to-end Home resolution of expired row with same TV id must keep unit_role=film")
        #expect(afterLiveHome.anchorKey == "时轨之门|2011")
    }

    @Test @MainActor func fix3N2FailedRequestsAfterSendingCountAgainstPageBudget() async throws {
        let dir = try makeTempDir062("flayer-fix3-n2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let now = Date()

        // Transport returns HTTP 500 on every TMDB search AFTER receiving the request.
        let transport = Stub062Transport { _ in
            ArtworkHTTPResponse(status: 500, body: Data())
        }
        let clock = Fake062Clock(start: now)
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let tmdb = try #require(online.tmdbClient())
        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdb, bangumi: nil, store: store, language: "zh-Hans", generation: store.currentGeneration,
            persistHistory: true, isAllowed: { true }, now: { now }
        )

        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "晴空物話|2009", folderTitle: "晴空物話", folderYear: 2009,
            tmdbTitle: "晴空物语", tmdbYear: 2009, genreIDs: [16]
        )
        let units: [TitleDetailDiscoveredUnit] = (1...5).map { idx in
            let name = "星尘航线\(idx)"
            let f = TitleDetailFile(id: Int64(idx), url: URL(fileURLWithPath: "/v/（2009）晴空物話/\(name)/01.mkv"), title: "01.mkv", duration: 5400)
            return TitleDetailDiscoveredUnit(
                key: name, folderName: name, folderURL: f.url.deletingLastPathComponent(),
                isWeakUnit: false, compositeTitle: "晴空物話 \(name)", compositeKey: "晴空物話\(name)",
                anchorTitle: "晴空物話", anchorYear: 2009, files: [f], classification: .filmLike
            )
        }
        let budget = UnitResolutionBudget(pageLimit: 8)
        let out = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: units),
            anchor: anchor,
            fetchers: fetchers,
            budget: budget
        )
        #expect(transport.recordedRequests.count == 8, "Failed 5xx sends must count against the 8-request page cap (got \(transport.recordedRequests.count))")
        #expect(budget.requestsSent == 8)
        #expect(out.requestsSent == 8)
        for u in units {
            #expect(store.onlineMatch(forKey: u.compositeKey, kind: "film") == nil, "5xx failures must never persist misses")
        }
    }

    @Test func fix3N3RolePathWithTMDBUnavailableMarksIncompleteAndPersistsNothing() async throws {
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: "星环战记|2012", folderTitle: "星环战记", folderYear: 2012,
            tmdbTitle: "星环战记", tmdbYear: 2012, genreIDs: [16]
        )
        let files = (1...3).map { n in
            TitleDetailFile(id: Int64(n), url: URL(fileURLWithPath: "/v/（2012）星环战记/前传/0\(n).mkv"), title: "0\(n).mkv", episode: n, duration: 1440)
        }
        let roleUnit = TitleDetailDiscoveredUnit(
            key: "前传", folderName: "前传", folderURL: files[0].url.deletingLastPathComponent(),
            isWeakUnit: false, compositeTitle: "星环战记 前传", compositeKey: "星环战记前传",
            anchorTitle: "星环战记", anchorYear: 2012, roleWord: .prequel, files: files, classification: .episodeLike
        )
        final class WriteRecorder: @unchecked Sendable {
            let lock = NSLock()
            var records: [OnlineMatchCacheRecord] = []
            func append(_ r: OnlineMatchCacheRecord) { lock.withLock { records.append(r) } }
            var all: [OnlineMatchCacheRecord] { lock.withLock { records } }
        }
        let writes = WriteRecorder()
        let fetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in .init([], didSendRequest: false, providerUnavailable: true) },
            findBangumiAnchor: { _, _ in .init(BangumiAnchorSubject(id: "3000", title: "星环战记", year: 2012), didSendRequest: true) },
            fetchBangumiRelations: { _ in
                .init([BangumiRelatedSubject(id: 4001, type: 2, name: "Star Ring Zero", nameCN: "星环战记：序章", relation: "前传", year: 2010)], didSendRequest: true)
            },
            writeCache: { writes.append($0) }
        )
        let out = await SeriesUnitResolver.resolveOnline(
            offline: .init(resolved: [:], needsCompositeSearch: [roleUnit]),
            anchor: anchor,
            fetchers: fetchers
        )
        #expect(out.resolved["前传"] == .unmatched, "TMDB unavailable must not fall back to a 7-day Bangumi match")
        #expect(writes.all.isEmpty, "N3: nothing persisted when TMDB is unavailable")
    }

    @Test @MainActor func fix3N5PersistKnownUnitRolesChecksOnlineMatchingSwitch() async throws {
        let dir = try makeTempDir062("flayer-fix3-n5")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let prefs = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        prefs.value.persistHistory = true
        prefs.value.onlinePosterMatching = false

        let home = FlayerHomeService(
            library: library, preferences: prefs, online: nil,
            builder: HomeModelBuilder(fileExists: { _ in true }), isPassive: false
        )
        defer { home.model.reader.close() }

        let now = Date()
        let homeRec = OnlineMatchCacheRecord(
            titleKey: "时轨之门静默星图的计算", kind: "film", provider: "tmdb", providerID: "9105",
            matchedTitle: "时轨之门：静默星图的计算", matchedYear: 2014,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "film", isMiss: false, fetchedAt: now, expiresAt: now.addingTimeInterval(3600)
        )
        // Home: matching OFF -> refuses write; matching ON -> writes!
        let wroteHomeOff = await home.titleDetail.persistKnownUnitRoles([homeRec])
        #expect(!wroteHomeOff)
        #expect(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film") == nil)

        prefs.value.onlinePosterMatching = true
        let wroteHomeOn = await home.titleDetail.persistKnownUnitRoles([homeRec])
        #expect(wroteHomeOn)
        #expect(store.onlineMatch(forKey: "时轨之门静默星图的计算", kind: "film")?.unitRole == "film")

        // Drive: matching OFF -> refuses write; matching ON -> writes!
        let driveRec = OnlineMatchCacheRecord(
            titleKey: "星环战记雾港", kind: "film", provider: "tmdb", providerID: "7111",
            matchedTitle: "星环战记：雾港", matchedYear: 2015,
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [16]),
            unitRole: "film", isMiss: false, fetchedAt: now, expiresAt: now.addingTimeInterval(3600)
        )
        let offPolicy = DrivePicturePolicy(persistHistory: true, onlineMatching: false, onlineNoticeAcknowledged: true)
        let onPolicy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: nil, artworkStore: store, language: { "zh-Hans" }, clock: { now }, policyProvider: { offPolicy })
        let wroteDriveOff = await lookup.persistKnownUnitRoles([driveRec], policy: offPolicy)
        #expect(!wroteDriveOff)
        #expect(store.onlineMatch(forKey: "星环战记雾港", kind: "film") == nil)

        let lookupOn = LiveDriveOnlineLookup(online: nil, artworkStore: store, language: { "zh-Hans" }, clock: { now }, policyProvider: { onPolicy })
        let wroteDriveOn = await lookupOn.persistKnownUnitRoles([driveRec], policy: onPolicy)
        #expect(wroteDriveOn)
        #expect(store.onlineMatch(forKey: "星环战记雾港", kind: "film")?.unitRole == "film")
    }

    @Test @MainActor func fix3RenderSurfaceDetailDriveSeriesUnits() throws {
        #expect(FlayerRenderSurfaces.all.contains { $0.name == "detail-drive-series-units" })
        let dir = try makeTempDir062("flayer-fix3-surface")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let state = NASBrowserState(environment: env, services: .fakes())
        FlayerRenderSurfaces.driveDetail(state, scene: .seriesUnits)
        let fixture = try #require(state.snapshotDetailFixture)
        #expect(fixture.local.isDrive == true)
        #expect(fixture.local.relatedSeries.count == 1)
        #expect(fixture.local.films.count == 1)
        let card = try #require(TitleDetailCard.presentation(
            local: fixture.local, tmdb: nil, enrichment: fixture.enrichment, seasonData: fixture.seasons,
            selectedGroup: .related(key: "0"), selectedFilm: nil, filmMatch: nil, filmDetails: nil,
            relatedDetails: fixture.relatedDetails, relatedEnrichments: fixture.relatedEnrichments,
            relatedSeasonData: fixture.relatedSeasonData, missing: []
        ))
        #expect(card.openStandaloneTitle == nil, "Drive detail related card must not render a dead standalone link")
        #expect(card.titlePrimary == "时轨之门 0")
        #expect(card.targetFile?.id == fixture.local.relatedSeries[0].episodes[1].id, "Active drive related card targets its own resumable episode, not parent S01")
        #expect(card.targetFile?.watched == false)
    }

    // MARK: - Fix Round 4 Regression Tests (S1-b, S5, N-b)

    @Test @MainActor func fix4S1bDriveSpecialsOnlyDoesNotCountAsUnitOrMergeSiblingSeasons() async throws {
        final class TrackingListing: DriveBrowserListing, @unchecked Sendable {
            let inner: FakeDriveListing
            private let lock = NSLock()
            private var readyCalls: [DriveFolderRef] = []
            init(_ inner: FakeDriveListing) { self.inner = inner }
            var listIfReadyCount: Int { lock.withLock { readyCalls.count } }
            var readyURLs: [URL] { lock.withLock { readyCalls.map(\.url) } }
            func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] { try await inner.list(folder) }
            func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
                lock.withLock { readyCalls.append(folder) }
                return try? await inner.list(folder)
            }
            func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
                inner.stableSource(for: entry, in: folder)
            }
        }

        let dir = try makeTempDir062("flayer-fix4-s1b")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)

        let rootURL = URL(string: "https://nas.example.invalid/")!
        let showURL = URL(string: "https://nas.example.invalid/Show-2011/")!
        let s1URL = URL(string: "https://nas.example.invalid/Show-2011/Season-1/")!
        let s2URL = URL(string: "https://nas.example.invalid/Show-2011/Season-2/")!
        let spURL = URL(string: "https://nas.example.invalid/Show-2011/Specials/")!
        let s1e1 = NetworkShareEntry(url: s1URL.appendingPathComponent("Show S01E01.mkv"), name: "Show S01E01.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let s1e2 = NetworkShareEntry(url: s1URL.appendingPathComponent("Show S01E02.mkv"), name: "Show S01E02.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let s2e1 = NetworkShareEntry(url: s2URL.appendingPathComponent("Show S02E01.mkv"), name: "Show S02E01.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let s2e2 = NetworkShareEntry(url: s2URL.appendingPathComponent("Show S02E02.mkv"), name: "Show S02E02.mkv", kind: .media, size: 1_000_000_000, modified: nil)
        let sp1 = NetworkShareEntry(url: spURL.appendingPathComponent("Show S00E01.mkv"), name: "Show S00E01.mkv", kind: .media, size: 800_000_000, modified: nil)
        let sp2 = NetworkShareEntry(url: spURL.appendingPathComponent("Show S00E02.mkv"), name: "Show S00E02.mkv", kind: .media, size: 800_000_000, modified: nil)

        // 1. Plain 0.6.1 season layout with Season 1 (opened), Season 2/, and Specials/ (S00E01, S00E02), no real unit ->
        //    exact 0.6.1 Season 1 rows only, 1 listIfReady call, 0 unit/movie searches.
        let listing = TrackingListing(FakeDriveListing(folders: [
            rootURL: [NetworkShareEntry(url: showURL, name: "Show (2011)", kind: .folder, size: nil, modified: nil)],
            showURL: [
                NetworkShareEntry(url: s1URL, name: "Season 1", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s2URL, name: "Season 2", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: spURL, name: "Specials", kind: .folder, size: nil, modified: nil),
            ],
            s1URL: [s1e1, s1e2],
            s2URL: [s2e1, s2e2],
            spURL: [sp1, sp2],
        ]))

        let validPNG = DriveFakePictures.block(seed: "show-sp-poster", width: 300, height: 450)
        let transport = Stub062Transport { req in
            if req.url.host == "image.tmdb.org" { return ArtworkHTTPResponse(status: 200, body: validPNG) }
            let path = req.url.path
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if path == "/3/configuration" {
                return jsonResponse062(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w500"]]])
            }
            if path == "/3/search/tv" && q == "Show" {
                return jsonResponse062(["results": [["id": 9310, "name": "Show", "first_air_date": "2011-05-01", "poster_path": "/show.jpg", "genre_ids": [18]]]])
            }
            if path == "/3/tv/9310" {
                return jsonResponse062([
                    "id": 9310, "name": "Show", "original_name": "Show", "original_language": "en",
                    "overview": "Show overview", "first_air_date": "2011-05-01", "episode_run_time": [45],
                    "genres": [["id": 18, "name": "Drama"]],
                    "seasons": [
                        ["season_number": 0, "name": "Specials", "episode_count": 2, "air_date": "2011-12-01"],
                        ["season_number": 1, "name": "Season 1", "episode_count": 2, "air_date": "2011-05-01"],
                        ["season_number": 2, "name": "Season 2", "episode_count": 2, "air_date": "2012-05-01"],
                    ],
                    "credits": ["cast": [["id": 1, "order": 0, "name": "Caleb Mercer", "character": "Lead"]]]
                ])
            }
            if path == "/3/tv/9310/season/1" {
                return jsonResponse062(["season_number": 1, "episodes": [
                    ["episode_number": 1, "name": "Pilot", "overview": "First."],
                    ["episode_number": 2, "name": "Second", "overview": "Second."],
                ]])
            }
            Issue.record("S1-b violation: unexpected TMDB call on specials-only layout: \(path)?query=\(q)")
            return jsonResponse062(["results": []])
        }
        let clock = Fake062Clock(start: Date())
        let online = OnlineArtworkService(
            transport: transport, clock: clock,
            keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
            isSwitchOn: { true }, isolated: false, minimumInterval: 0
        )
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: store, language: { "zh-Hans" }, clock: { clock.now() }, policyProvider: { policy })
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: listing, watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: lookup)
        )
        state.recordsHistory = { true }
        state.lookupPolicy = { policy }
        state.detailUnitDiscoverer = DriveDetailUnitDiscoverer()
        state.seedForSnapshot(
            selection: .drive("nas"),
            path: [
                NASBrowserState.Crumb(title: "NAS", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "Show (2011)", target: .remote(RemoteDriveFolder(url: showURL))),
                NASBrowserState.Crumb(title: "Season 1", target: .remote(RemoteDriveFolder(url: s1URL))),
            ],
            files: [s1e1, s1e2]
        )
        state.showDetail(s1e1)
        let binding = try #require(state.detail?.binding)
        let baseline061FileIDs = binding.local.files.map(\.id)
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let t = model.driveUnitDiscoveryTask { await t.value }

        #expect(listing.listIfReadyCount == 1, "Specials-only layout must list only the series root (got \(listing.listIfReadyCount))")
        #expect(listing.readyURLs == [showURL])
        #expect(model.local.files.map(\.id) == baseline061FileIDs, "Exact 0.6.1 Season 1 rows only")
        #expect(model.local.seasons.map(\.id) == [.numbered(1)])
        #expect(model.local.discoveredUnits.isEmpty)

        // 2. Defense-in-depth in TitleDetailModel: even if `discoverUnits` directly returns a specials-only unit,
        //    TitleDetailModel ignores it and leaves the 0.6.1 page unchanged.
        let spFile = TitleDetailFile(id: 9001, url: sp1.url, title: sp1.name, season: 0, episode: 1, isSpecial: true)
        let specialsOnlyResult = DriveDetailUnitDiscoveryResult(
            units: [TitleDetailDiscoveredUnit(
                key: "Specials", folderName: "Specials", folderURL: spURL, isWeakUnit: false,
                compositeTitle: "Show Specials", compositeKey: "showspecials",
                anchorTitle: "Show", anchorYear: 2011, roleWord: .specials,
                files: [spFile], classification: .episodeLike
            )],
            extraEpisodes: [TitleDetailFile(id: 9002, url: s2e1.url, title: s2e1.name, season: 2, episode: 1)]
        )
        let directBinding = DriveDetailBinding(
            output: try #require(state.detailOutput(for: s1e1)),
            historyOn: { true },
            discoverUnits: { specialsOnlyResult }
        )
        let directModel = TitleDetailModel(drive: directBinding)
        await directModel.run()
        if let t = directModel.driveUnitDiscoveryTask { await t.value }
        #expect(directModel.local.files.map(\.id) == baseline061FileIDs)
        #expect(directModel.local.seasons.map(\.id) == [.numbered(1)])
        #expect(directModel.local.discoveredUnits.isEmpty)

        // 3. Same specials-only check with 3 numbered files in Specials/ (which would classify as episodeLike):
        //    still returns 0 units, 1 listIfReady call, and exact 0.6.1 Season 1 rows only.
        let sp3 = NetworkShareEntry(url: spURL.appendingPathComponent("Show S00E03.mkv"), name: "Show S00E03.mkv", kind: .media, size: 800_000_000, modified: nil)
        let threeSpecialsListing = TrackingListing(FakeDriveListing(folders: [
            showURL: [
                NetworkShareEntry(url: s1URL, name: "Season 1", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s2URL, name: "Season 2", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: spURL, name: "Specials", kind: .folder, size: nil, modified: nil),
            ],
            s1URL: [s1e1, s1e2],
            s2URL: [s2e1, s2e2],
            spURL: [sp1, sp2, sp3],
        ]))
        let threeSpecialsResult = await DriveDetailUnitDiscoverer().discoverUnits(
            seriesRoot: DriveFolderRef(source: .remote(driveID: "nas"), url: showURL),
            seriesRootName: "Show (2011)",
            seriesRootAncestors: [],
            seriesTitleKey: "show|2011",
            currentFolder: DriveFolderRef(source: .remote(driveID: "nas"), url: s1URL),
            currentFolderEntries: [s1e1, s1e2],
            seriesMedianEpisodeSeconds: 1440,
            listing: threeSpecialsListing,
            watch: FakeDriveWatchStore()
        )
        #expect(threeSpecialsListing.listIfReadyCount == 1)
        #expect(threeSpecialsResult.units.isEmpty && threeSpecialsResult.extraEpisodes.isEmpty)

        // 4. When a real unit (` 0/`) IS present alongside `Specials/` (3 numbered files) and `Season 2/`, `Specials/` is still handled as before.
        let unitZeroURL = URL(string: "https://nas.example.invalid/Show-2011/zero/")!
        let zeroEps = (1...3).map { n in
            NetworkShareEntry(url: unitZeroURL.appendingPathComponent("0\(n).mkv"), name: "0\(n).mkv", kind: .media, size: 1_000_000_000, modified: nil)
        }
        let withUnitListing = TrackingListing(FakeDriveListing(folders: [
            showURL: [
                NetworkShareEntry(url: s1URL, name: "Season 1", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s2URL, name: "Season 2", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: spURL, name: "Specials", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: unitZeroURL, name: " 0", kind: .folder, size: nil, modified: nil),
            ],
            s1URL: [s1e1, s1e2],
            s2URL: [s2e1, s2e2],
            spURL: [sp1, sp2, sp3],
            unitZeroURL: zeroEps,
        ]))
        let withUnitResult = await DriveDetailUnitDiscoverer().discoverUnits(
            seriesRoot: DriveFolderRef(source: .remote(driveID: "nas"), url: showURL),
            seriesRootName: "Show (2011)",
            seriesRootAncestors: [],
            seriesTitleKey: "show|2011",
            currentFolder: DriveFolderRef(source: .remote(driveID: "nas"), url: s1URL),
            currentFolderEntries: [s1e1, s1e2],
            seriesMedianEpisodeSeconds: 1440,
            listing: withUnitListing,
            watch: FakeDriveWatchStore()
        )
        #expect(withUnitResult.units.contains { $0.folderName == "0" && $0.roleWord == nil })
        #expect(withUnitResult.units.contains { $0.folderName == "Specials" && $0.roleWord == .specials })
        #expect(withUnitResult.extraEpisodes.contains { $0.season == 2 })
        #expect(withUnitResult.extraEpisodes.contains { $0.season == 0 })
    }

    @Test @MainActor func fix4NbDriveUnitCandidatesSortedLocalizedStandardBeforeTwelveCap() async throws {
        let bigShowURL = URL(string: "https://nas.example.invalid/BigShow/")!
        let bigS1URL = URL(string: "https://nas.example.invalid/BigShow/S01/")!
        var folders: [URL: [NetworkShareEntry]] = [
            bigS1URL: [
                NetworkShareEntry(url: bigS1URL.appendingPathComponent("BigShow S01E01.mkv"), name: "BigShow S01E01.mkv", kind: .media, size: 1_000, modified: nil),
                NetworkShareEntry(url: bigS1URL.appendingPathComponent("BigShow S01E02.mkv"), name: "BigShow S01E02.mkv", kind: .media, size: 1_000, modified: nil),
            ],
        ]
        var rootChildren: [NetworkShareEntry] = [
            NetworkShareEntry(url: bigS1URL, name: "S01", kind: .folder, size: nil, modified: nil),
        ]
        // Feed 15 unit folders in reverse order (15 down to 1) so listing order differs from localizedStandardCompare!
        for u in stride(from: 15, through: 1, by: -1) {
            let uURL = URL(string: "https://nas.example.invalid/BigShow/unit-\(u)/")!
            rootChildren.append(NetworkShareEntry(url: uURL, name: "番外卷\(u)", kind: .folder, size: nil, modified: nil))
            folders[uURL] = [NetworkShareEntry(url: uURL.appendingPathComponent("01.mkv"), name: "01.mkv", kind: .media, size: 5_000, modified: nil)]
        }
        folders[bigShowURL] = rootChildren
        let discoverer = DriveDetailUnitDiscoverer()
        let result = await discoverer.discoverUnits(
            seriesRoot: DriveFolderRef(source: .remote(driveID: "nas"), url: bigShowURL),
            seriesRootName: "BigShow",
            seriesRootAncestors: [],
            seriesTitleKey: "bigshow",
            currentFolder: DriveFolderRef(source: .remote(driveID: "nas"), url: bigS1URL),
            currentFolderEntries: folders[bigS1URL] ?? [],
            seriesMedianEpisodeSeconds: 1440,
            listing: FakeDriveListing(folders: folders),
            watch: FakeDriveWatchStore()
        )
        #expect(result.units.count == 12)
        #expect(result.units.map(\.folderName) == (1...12).map { "番外卷\($0)" })
    }

    @Test @MainActor func fix4S5DriveWithUnitsTargetsClickedFileOnOwnSeasonAndRelatedNextOnRelatedGroup() async throws {
        let dir = try makeTempDir062("flayer-fix4-s5")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let now = Date()
        // Seed related series `时轨之门 0` and film unit `雾港的回声` so Layout A resolves offline cleanly.
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门0", kind: "series", provider: "tmdb", providerID: "9102",
            matchedTitle: "时轨之门 0", matchedYear: 2018,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "series", fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ))
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门雾港的回声", kind: "film", provider: "tmdb", providerID: "7001",
            matchedTitle: "时轨之门：雾港的回声", matchedYear: 2013,
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [16]),
            unitRole: "film", fetchedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)
        ))

        let rootURL = URL(string: "https://nas.example.invalid/")!
        let seriesURL = URL(string: "https://nas.example.invalid/chrono-2011/")!
        let s01URL = URL(string: "https://nas.example.invalid/chrono-2011/S01/")!
        let zeroURL = URL(string: "https://nas.example.invalid/chrono-2011/zero/")!
        let fogURL = URL(string: "https://nas.example.invalid/chrono-2011/fog/")!

        // All 5 S01 episodes are unwatched; user opens S01E05!
        let s01Entries = (1...5).map { n in
            NetworkShareEntry(
                url: s01URL.appendingPathComponent("【S01】【0\(n)】【开端\(n)】.mkv"),
                name: "【S01】【0\(n)】【开端\(n)】.mkv", kind: .media, size: 1_500_000_000, modified: nil
            )
        }
        let zeroEntries = (1...4).map { n in
            NetworkShareEntry(
                url: zeroURL.appendingPathComponent("【0\(n)】【回响\(n)】.mkv"),
                name: "【0\(n)】【回响\(n)】.mkv", kind: .media, size: 1_400_000_000, modified: nil
            )
        }
        let fogEntry = NetworkShareEntry(url: fogURL.appendingPathComponent("01.mkv"), name: "01.mkv", kind: .media, size: 5_200_000_000, modified: nil)

        // Mark `时轨之门 0` E1 watched so E2 is the related group's next-up file.
        let watchStore = FakeDriveWatchStore(rows: [
            DriveFileIdentity.libraryPath(for: MediaSource(url: zeroEntries[0].url, kind: .url, title: zeroEntries[0].name)):
                DriveWatchState(watched: true, position: nil, duration: 1440, lastPlayed: now)
        ])
        let listing = FakeDriveListing(folders: [
            rootURL: [NetworkShareEntry(url: seriesURL, name: "（2011）时轨之门", kind: .folder, size: nil, modified: nil)],
            seriesURL: [
                NetworkShareEntry(url: s01URL, name: "S01", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: zeroURL, name: " 0", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: fogURL, name: "雾港的回声", kind: .folder, size: nil, modified: nil),
            ],
            s01URL: s01Entries,
            zeroURL: zeroEntries,
            fogURL: [fogEntry],
        ])
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: false, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: nil, artworkStore: store, language: { "zh-Hans" }, clock: { now }, policyProvider: { policy })
        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: listing, watch: watchStore, pictures: GeneratedOnlyDrivePictureService(), lookup: lookup)
        )
        state.recordsHistory = { true }
        state.lookupPolicy = { policy }
        state.detailUnitDiscoverer = DriveDetailUnitDiscoverer()
        state.seedForSnapshot(
            selection: .drive("nas"),
            path: [
                NASBrowserState.Crumb(title: "NAS", target: .remote(RemoteDriveFolder(url: rootURL))),
                NASBrowserState.Crumb(title: "（2011）时轨之门", target: .remote(RemoteDriveFolder(url: seriesURL))),
                NASBrowserState.Crumb(title: "S01", target: .remote(RemoteDriveFolder(url: s01URL))),
            ],
            files: s01Entries
        )
        // Open detail on unwatched S01E05 while S01E01 is also unwatched.
        state.showDetail(s01Entries[4])
        let binding = try #require(state.detail?.binding)
        let model = TitleDetailModel(drive: binding)
        await model.run()
        if let t = model.driveUnitDiscoveryTask { await t.value }

        let e05ID = DriveTitleDetailSource.fileID(for: s01Entries[4].url)
        let relE02ID = DriveTitleDetailSource.fileID(for: zeroEntries[1].url)
        #expect(model.local.relatedSeries.count == 1)
        #expect(model.local.films.count == 1)
        #expect(model.local.playbackFile?.id == e05ID)

        func requestURL(_ req: FlayerOpenRequest?) -> URL? {
            guard let req, case .url(let u) = req.source else { return nil }
            return u
        }

        // 1a. Default initial group (`selectedSeason == nil` -> Season 1, containing clicked E05) targets E05.
        model.selectedSeason = nil
        let initialHeader = DriveDetailScreen.headerState(for: model)
        #expect(initialHeader.presentation == nil)
        #expect(initialHeader.primary.title == FL("播放 第 5 集"))
        #expect(requestURL(initialHeader.continueRequest) == s01Entries[4].url)
        #expect(initialHeader.targetFile?.id == e05ID)

        // 1b. Explicit Season 1 active (contains clicked E05): header reads `播放 第 5 集`, play starts E05, mark targets E05, sticky matches drive-without-units.
        model.selectedSeason = TitleDetailSeason.ID.numbered(1)
        let ownHeader = DriveDetailScreen.headerState(for: model)
        #expect(ownHeader.presentation == nil, "Drive header uses standard drive presentation on the clicked file's own group")
        #expect(ownHeader.primary.title == FL("播放 第 5 集"))
        #expect(requestURL(ownHeader.continueRequest) == s01Entries[4].url)
        #expect(ownHeader.targetFile?.id == e05ID)
        #expect(ownHeader.stickyTitle == model.local.displayTitle)

        // Even if a non-nil GroupPresentation for Season 1 is passed to TitleDetailView's drive buttonRow helper, it still targets E05.
        let rawS1Pres = TitleDetailCard.presentation(
            local: model.local, tmdb: model.tmdb, enrichment: model.enrichment, seasonData: model.seasonData,
            selectedGroup: TitleDetailSeason.ID.numbered(1), selectedFilm: model.selectedFilm, filmMatch: nil, filmDetails: nil,
            relatedDetails: [:], relatedEnrichments: [:], relatedSeasonData: [:], missing: []
        )
        let s1ButtonTarget = TitleDetailCard.driveButtonTarget(
            local: model.local, presentation: rawS1Pres, selectedGroup: TitleDetailSeason.ID.numbered(1), selectedFilm: model.selectedFilm
        )
        #expect(!s1ButtonTarget.usesGroupTarget)
        #expect(requestURL(s1ButtonTarget.continueRequest) == s01Entries[4].url)
        #expect(s1ButtonTarget.targetFile?.id == e05ID)

        // 2. Switch to related-series group `时轨之门 0`: targets that group's next-up file (E2), not E05.
        model.selectedSeason = TitleDetailSeason.ID.related(key: "0")
        let relHeader = DriveDetailScreen.headerState(for: model)
        #expect(relHeader.presentation != nil)
        #expect(relHeader.presentation?.titlePrimary == "时轨之门 0")
        #expect(requestURL(relHeader.continueRequest) == zeroEntries[1].url)
        #expect(relHeader.targetFile?.id == relE02ID)
        #expect(relHeader.stickyTitle == "时轨之门 0")
        let relButtonTarget = TitleDetailCard.driveButtonTarget(
            local: model.local, presentation: relHeader.presentation, selectedGroup: TitleDetailSeason.ID.related(key: "0"), selectedFilm: model.selectedFilm
        )
        #expect(relButtonTarget.usesGroupTarget)
        #expect(requestURL(relButtonTarget.continueRequest) == zeroEntries[1].url)
        #expect(relButtonTarget.targetFile?.id == relE02ID)

        // 3. Switch to `剧场版` film unit (`雾港的回声`): targets that film, not E05.
        model.selectedSeason = TitleDetailSeason.ID.films
        let filmHeader = DriveDetailScreen.headerState(for: model)
        #expect(filmHeader.presentation != nil)
        #expect(requestURL(filmHeader.continueRequest) == fogEntry.url)
        #expect(filmHeader.targetFile?.url == fogEntry.url)
    }
}
