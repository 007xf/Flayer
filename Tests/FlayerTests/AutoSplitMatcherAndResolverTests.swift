import Foundation
import Testing
@testable import Flayer

private struct SplitMix64TestRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }
}

@Suite("0.7.0 parser, exact-number matcher, baseKey, and folder-season auto-split")
struct AutoSplitMatcherAndResolverTests {
    // MARK: - MediaTitleParser.seasonFromFolder

    @Test func seasonFromFolderDistinguishesFolderLabelsFromExplicitFileMarkers() {
        // F1: bare trailing number inside `第二季` -> season comes from folder.
        let f1 = MediaTitleParser.parse(
            name: "Sky Tale 2 [01][Ma10p_2160p][x265_flac_ass].mkv",
            parents: ["动漫", "（2009）晴空物语", "第二季"]
        )
        #expect(f1.title == "晴空物语")
        #expect(f1.year == 2009)
        #expect(f1.titleKey == "晴空物语|2009")
        #expect(f1.season == 2)
        #expect(f1.seasonFromFolder == true)
        #expect(f1.episode == 1)
        #expect(f1.alternateTitle == "Sky Tale 2")

        // Explicit `S2` inside `第二季` -> season comes from file name.
        let explicitS2 = MediaTitleParser.parse(
            name: "Sky Tale S2 [01][Ma10p_2160p][x265_flac_ass].mkv",
            parents: ["动漫", "（2009）晴空物语", "第二季"]
        )
        #expect(explicitS2.season == 2)
        #expect(explicitS2.seasonFromFolder == false)
        #expect(explicitS2.episode == 1)

        // Conventional `S02E01` inside `Season 2` -> season comes from file name.
        let s02e01 = MediaTitleParser.parse(
            name: "Sky Tale S02E01.mkv",
            parents: ["剧集", "晴空物语 (2009)", "Season 2"]
        )
        #expect(s02e01.season == 2)
        #expect(s02e01.seasonFromFolder == false)
        #expect(s02e01.episode == 1)

        // Explicit `第2季` / BE1 leading `第01集 ... 第二季 01` inside `第二季` -> season comes from file name.
        let chineseSeasonLeaf = MediaTitleParser.parse(
            name: "第01集 星环战记 第二季 01 那些年的放学时间.mp4",
            parents: ["动漫", "星环战记", "第二季"]
        )
        #expect(chineseSeasonLeaf.season == 2)
        #expect(chineseSeasonLeaf.seasonFromFolder == false)
        #expect(chineseSeasonLeaf.episode == 1)

        // Bare numbered file inside `第二季` -> season comes from folder.
        let bareEpisode = MediaTitleParser.parse(
            name: "01.mkv",
            parents: ["动漫", "（2009）晴空物语", "第二季"]
        )
        #expect(bareEpisode.season == 2)
        #expect(bareEpisode.seasonFromFolder == true)
        #expect(bareEpisode.episode == 1)

        // BE1 quoted-ordinal file inside `第二季` -> season comes from folder, ordinal promoted to episode.
        let quotedOrdinal = MediaTitleParser.parse(
            name: "01｜“灯塔的约定”.mkv",
            parents: ["动漫", "（2009）晴空物语", "第二季"]
        )
        #expect(quotedOrdinal.season == 2)
        #expect(quotedOrdinal.seasonFromFolder == true)
        #expect(quotedOrdinal.episode == 1)
    }

    @Test func seasonFromFolderEdgeCasesForTitledPacksBareFoldersSpecialsAndNonSeasonFolders() {
        // Case D: titled season-pack folder supplying season to bare file vs explicit S02E01 file.
        let packBare = MediaTitleParser.parse(name: "01.mkv", parents: ["动漫", "晴空物语 第二季"])
        #expect(packBare.season == 2)
        #expect(packBare.seasonFromFolder == true)

        let packExplicit = MediaTitleParser.parse(name: "晴空物语 S02E01.mkv", parents: ["动漫", "晴空物语 第二季"])
        #expect(packExplicit.season == 2)
        #expect(packExplicit.seasonFromFolder == false)

        // Bare season folder itself (`isFolder: true`).
        let bareSeasonFolder = MediaTitleParser.parse(
            name: "第二季",
            isFolder: true,
            parents: ["动漫", "（2009）晴空物语"]
        )
        #expect(bareSeasonFolder.season == 2)
        #expect(bareSeasonFolder.seasonFromFolder == true)

        let specialsFolder = MediaTitleParser.parse(
            name: "Specials",
            isFolder: true,
            parents: ["动漫", "（2009）晴空物语"]
        )
        #expect(specialsFolder.season == 0)
        #expect(specialsFolder.seasonFromFolder == false)

        // Season 0 / specials never report `seasonFromFolder == true`.
        let inSpecials = MediaTitleParser.parse(name: "01.mkv", parents: ["动漫", "（2009）晴空物语", "Specials"])
        #expect(inSpecials.season == 0)
        #expect(inSpecials.seasonFromFolder == false)

        let inSeasonZero = MediaTitleParser.parse(name: "01.mkv", parents: ["动漫", "（2009）晴空物语", "Season 0"])
        #expect(inSeasonZero.season == 0)
        #expect(inSeasonZero.seasonFromFolder == false)

        let ovaInSeason2 = MediaTitleParser.parse(name: "Sky Tale OVA 01.mkv", parents: ["动漫", "（2009）晴空物语", "第二季"])
        #expect(ovaInSeason2.season == 0)
        #expect(ovaInSeason2.seasonFromFolder == false)

        let decimalInSeason2 = MediaTitleParser.parse(name: "Sky Tale 2 - 08.5.mkv", parents: ["动漫", "（2009）晴空物语", "第二季"])
        #expect(decimalInSeason2.season == 0)
        #expect(decimalInSeason2.seasonFromFolder == false)

        // Case B (films folder) and Case C (weak unit folder) never set `seasonFromFolder`.
        let filmInMovies = MediaTitleParser.parse(name: "归航.mkv", parents: ["动漫", "（2009）晴空物语", "剧场版合集"])
        #expect(filmInMovies.season == nil)
        #expect(filmInMovies.seasonFromFolder == false)

        let epInWeakUnit = MediaTitleParser.parse(name: "01.mkv", parents: ["动漫", "（2011）时轨之门", "2"])
        #expect(epInWeakUnit.season == nil)
        #expect(epInWeakUnit.seasonFromFolder == false)
    }

    // MARK: - Opt-in Exact-Number Matching

    @Test func preferExactNumberBeatsSeasonEntryOnlyWhenOptedIn() {
        let standalone = ArtworkCandidate(providerID: "200", names: ["晴空物语2", "Sky Tale 2"], year: 2013, imageText: "/p2.jpg", kindMatches: true, isSeries: true)
        let seasonEntry = ArtworkCandidate(providerID: "201", names: ["晴空物语 第二季", "Sky Tale 2nd Season"], year: 2013, imageText: "/s2.jpg", kindMatches: true, isSeries: true)
        let queryZH = ArtworkQuery(title: "晴空物语 2", year: nil, kind: .series)
        let queryEN = ArtworkQuery(title: "Sky Tale 2", year: nil, kind: .series)

        for ordered in [[standalone, seasonEntry], [seasonEntry, standalone]] {
            // Default mode preserves existing season-entry preference.
            #expect(ArtworkTitleMatcher.best(for: queryZH, among: ordered)?.candidate.providerID == "201")
            #expect(ArtworkTitleMatcher.best(for: queryEN, among: ordered)?.candidate.providerID == "201")

            // Opt-in mode lets stand-alone exact number beat season reading in either order.
            let zhMatch = ArtworkTitleMatcher.bestMatch(for: queryZH, among: ordered, preferExactNumber: true)
            #expect(zhMatch?.candidate.providerID == "200")
            #expect(zhMatch?.comparison.exactNumber == true)
            #expect(zhMatch?.comparison.seasonMatches == false)

            let enMatch = ArtworkTitleMatcher.bestMatch(for: queryEN, among: ordered, preferExactNumber: true)
            #expect(enMatch?.candidate.providerID == "200")
            #expect(enMatch?.comparison.exactNumber == true)
            #expect(ArtworkTitleMatcher.best(for: queryEN, among: ordered, preferExactNumber: true)?.candidate.providerID == "200")
        }

        // A candidate carrying both a season-style localized title and an exact-number original title keeps `exactNumber == true`.
        let mixedNames = ArtworkCandidate(providerID: "202", names: ["晴空物语 第二季", "Sky Tale 2"], year: 2013, imageText: "/m.jpg", kindMatches: true, isSeries: true)
        let mixedMatch = ArtworkTitleMatcher.bestMatch(
            for: ArtworkQuery(title: "晴空物语 2", alternateTitle: "Sky Tale 2", year: nil, kind: .series),
            among: [mixedNames],
            preferExactNumber: true
        )
        #expect(mixedMatch?.candidate.providerID == "202")
        #expect(mixedMatch?.comparison.exactNumber == true)

        // Base title without number and wrong instalment number are always rejected.
        let baseOnly = ArtworkCandidate(providerID: "100", names: ["晴空物语", "Sky Tale"], year: 2009, imageText: "/p1.jpg", kindMatches: true, isSeries: true)
        let third = ArtworkCandidate(providerID: "300", names: ["晴空物语3", "Sky Tale 3"], year: 2016, imageText: "/p3.jpg", kindMatches: true, isSeries: true)
        #expect(ArtworkTitleMatcher.bestMatch(for: queryZH, among: [baseOnly, third], preferExactNumber: true) == nil)
    }

    @Test func yearAgreesDropsLaterSequelWhenFolderYearIsPassed() {
        // Confirms why D1 passes `year: nil` into `ArtworkTitleMatcher` and enforces `candidateYear >= anchorYear - 1` separately.
        let sequel = ArtworkCandidate(providerID: "200", names: ["晴空物语2"], year: 2013, imageText: "/p2.jpg", kindMatches: true, isSeries: true)
        #expect(ArtworkTitleMatcher.yearAgrees(2009, 2013, series: true) == false)
        #expect(ArtworkTitleMatcher.bestMatch(for: ArtworkQuery(title: "晴空物语 2", year: 2009, kind: .series), among: [sequel], preferExactNumber: true) == nil)
        #expect(ArtworkTitleMatcher.bestMatch(for: ArtworkQuery(title: "晴空物语 2", year: nil, kind: .series), among: [sequel], preferExactNumber: true)?.candidate.providerID == "200")
    }

    // MARK: - SeriesFilmRules.baseKey & #sN

    @Test func baseKeyPreservesUnitScopeSuffixAndNeverCollidesWithAnchor() {
        #expect(SeriesFilmRules.baseKey(of: "晴空物语|2009") == "晴空物语")
        #expect(SeriesFilmRules.baseKey(of: "晴空物语") == "晴空物语")
        #expect(SeriesFilmRules.baseKey(of: "晴空物语|2009#film") == "晴空物语")
        #expect(SeriesFilmRules.baseKey(of: "晴空物语|2009#s2") == "晴空物语#s2")
        #expect(SeriesFilmRules.baseKey(of: "晴空物语#s2") == "晴空物语#s2")
        #expect(SeriesFilmRules.baseKey(of: "晴空物语|2009#s2") != SeriesFilmRules.baseKey(of: "晴空物语|2009"))

        // Seeded property test: unit base key always preserves `#sN` and never equals anchor base key.
        let seed: UInt64 = 0x0700_BE20
        var rng = SplitMix64TestRNG(seed: seed)
        let titles = ["晴空物语", "时轨之门", "星环战记", "雾港的回声", "灯塔的约定", "归航"]
        for i in 0..<60 {
            let title = titles[rng.int(in: 0...(titles.count - 1))]
            let dated = rng.int(in: 0...1) == 1
            let year = rng.int(in: 1995...2025)
            let season = rng.int(in: 1...12)
            let anchorKey = MediaTitleParser.titleKey(title: title, year: dated ? year : nil)
            let unitKey = SeriesUnitScope.unitKey(anchorKey: anchorKey, season: season)
            let anchorBase = SeriesFilmRules.baseKey(of: anchorKey)
            let unitBase = SeriesFilmRules.baseKey(of: unitKey)
            #expect(unitBase == "\(anchorBase)#s\(season)", "seed=\(seed) iter=\(i) unitKey=\(unitKey)")
            #expect(unitBase != anchorBase, "seed=\(seed) iter=\(i) unitKey=\(unitKey)")
        }
    }

    // MARK: - SeriesUnitResolver.resolveFolderSeasonUnits (F1 5-step pass)

    private func makeAnchor(
        seriesKey: String = "晴空物语|2009",
        folderTitle: String = "晴空物语",
        folderYear: Int? = 2009,
        tmdbTitle: String? = "晴空物语",
        tmdbOriginalTitle: String? = "Sky Tale",
        tmdbYear: Int? = 2009,
        tmdbSeasons: [TMDBSeasonSummary] = [],
        provider: String? = ArtworkService.tmdb.rawValue,
        tmdbID: String? = "100",
        bangumiSubjectID: String? = nil
    ) -> SeriesUnitResolver.AnchorContext {
        SeriesUnitResolver.AnchorContext(
            seriesKey: seriesKey,
            folderTitle: folderTitle,
            folderYear: folderYear,
            tmdbTitle: tmdbTitle,
            tmdbOriginalTitle: tmdbOriginalTitle,
            tmdbYear: tmdbYear,
            tmdbSeasons: tmdbSeasons,
            anchorMedia: .tv,
            provider: provider,
            tmdbID: tmdbID,
            bangumiSubjectID: bangumiSubjectID,
            genreIDs: [16]
        )
    }

    private func parsedF1UnitFiles(count: Int, prefix: String = "Sky Tale 2", folder: String = "第二季") -> [SeriesUnitResolver.FolderSeasonUnitFile] {
        (1...count).map { ep in
            let name = String(format: "%@ [%02d][Ma10p_2160p][x265_flac_ass].mkv", prefix, ep)
            let parsed = MediaTitleParser.parse(name: name, parents: ["动漫", "（2009）晴空物语", folder])
            return SeriesUnitResolver.FolderSeasonUnitFile(parsed: parsed)
        }
    }

    @Test func f1HappyPathSplitsStandaloneSequelOverSeasonEntryAndPreservesPrivacy() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var searches: [String] = []
            var seasonFetches: [String] = []
            func addSearch(_ q: String) { lock.withLock { searches.append(q) } }
            func addSeasonFetch(_ id: String) { lock.withLock { seasonFetches.append(id) } }
        }
        let recorder = Recorder()

        let fetchers = UnitResolverFetchers(
            searchTMDB: { media, query in
                #expect(media == .tv)
                recorder.addSearch(query)
                // Return season-labelled entry FIRST and stand-alone sequel SECOND to verify `preferExactNumber`.
                return .init([
                    UnitSearchCandidate(media: .tv, id: "201", title: "晴空物语 第二季", originalTitle: "Sky Tale 2nd Season", year: 2013),
                    UnitSearchCandidate(media: .tv, id: "200", title: "晴空物语2", originalTitle: "Sky Tale 2", year: 2013, posterPath: "/sky2.jpg"),
                ])
            },
            fetchAnchorSeasons: { id in
                recorder.addSeasonFetch(id)
                if id == "100" {
                    return .init([TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", episodeCount: 26)])
                }
                if id == "200" {
                    return .init([TMDBSeasonSummary(seasonNumber: 1, name: "第 1 季", episodeCount: 13)])
                }
                return .init([])
            }
        )

        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: parsedF1UnitFiles(count: 13),
            unit1AlternateTitles: ["Sky Tale"]
        )
        let output = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [candidate],
            fetchers: fetchers
        )

        #expect(output.requestsSent == 3)
        #expect(recorder.searches == ["晴空物语 2"])
        #expect(recorder.seasonFetches == ["100", "200"])
        guard case .split(let match) = output.outcomes[2] else {
            Issue.record("Expected split outcome for F1, got \(String(describing: output.outcomes[2]))")
            return
        }
        #expect(match.provider == ArtworkService.tmdb.rawValue)
        #expect(match.providerID == "200")
        #expect(match.media == .tv)
        #expect(match.matchedTitle == "晴空物语2")
        #expect(match.matchedYear == 2013)
        #expect(match.posterPath == "/sky2.jpg")
    }

    @Test func altTitleSearchFallbackSplitsWhenAnchorCompositeSearchMisses() async {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var searches: [String] = []
            func add(_ q: String) { lock.withLock { searches.append(q) } }
        }
        let recorder = Recorder()

        let fetchers = UnitResolverFetchers(
            searchTMDB: { _, query in
                recorder.add(query)
                if query == "Sky Tale 2" {
                    return .init([
                        UnitSearchCandidate(media: .tv, id: "200", title: "晴空物语 续章", originalTitle: "Sky Tale 2", year: 2013),
                    ])
                }
                return .init([])
            },
            fetchAnchorSeasons: { id in
                if id == "100" { return .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)]) }
                if id == "200" { return .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)]) }
                return .init([])
            }
        )

        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: parsedF1UnitFiles(count: 2),
            unit1AlternateTitles: ["Sky Tale"]
        )
        let output = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [candidate],
            fetchers: fetchers
        )

        #expect(recorder.searches == ["晴空物语 2", "Sky Tale 2"])
        #expect(output.requestsSent == 4)
        if case .split(let match) = output.outcomes[2] {
            #expect(match.providerID == "200")
        } else {
            Issue.record("Expected alt-title fallback split, got \(String(describing: output.outcomes[2]))")
        }
    }

    @Test func anchorWithSeasonNKeepsSeasonNEvenWhenSeparateEntryExists() async {
        let fetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                Issue.record("Search must not be sent when anchor TMDB seasons include season 2")
                return .init([UnitSearchCandidate(media: .tv, id: "200", title: "晴空物语2", year: 2013)])
            },
            fetchAnchorSeasons: { _ in
                .init([
                    TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26),
                    TMDBSeasonSummary(seasonNumber: 2, episodeCount: 13),
                ])
            }
        )

        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: parsedF1UnitFiles(count: 13),
            unit1AlternateTitles: ["Sky Tale"]
        )
        let output = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [candidate],
            fetchers: fetchers
        )

        #expect(output.outcomes[2] == .unchanged)
        #expect(output.requestsSent == 1)
    }

    @Test func nonTMDBOfflineFetchFailedAndLockedAnchorsKeep062Behaviour() async {
        let files = parsedF1UnitFiles(count: 13)
        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: files,
            unit1AlternateTitles: ["Sky Tale"]
        )

        let noCallsFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in Issue.record("Unexpected search"); return .init([]) },
            fetchAnchorSeasons: { _ in Issue.record("Unexpected season fetch"); return .init([]) }
        )

        // Bangumi anchor -> 0 requests, unchanged.
        let bgmOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(provider: ArtworkService.bangumi.rawValue, tmdbID: nil, bangumiSubjectID: "9001"),
            candidates: [candidate],
            fetchers: noCallsFetchers
        )
        #expect(bgmOut.outcomes[2] == .unchanged)
        #expect(bgmOut.requestsSent == 0)

        // TVmaze anchor -> 0 requests, unchanged.
        let tvmazeOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(provider: ArtworkService.tvmaze.rawValue, tmdbID: nil),
            candidates: [candidate],
            fetchers: noCallsFetchers
        )
        #expect(tvmazeOut.outcomes[2] == .unchanged)
        #expect(tvmazeOut.requestsSent == 0)

        // User-locked anchor -> 0 requests, unchanged (both without and with preloaded seasons).
        let lockedAnchorOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            anchorIsUserLocked: true,
            candidates: [candidate],
            fetchers: noCallsFetchers
        )
        #expect(lockedAnchorOut.outcomes[2] == .unchanged)
        #expect(lockedAnchorOut.requestsSent == 0)

        let lockedAnchorPreloadedOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)]),
            anchorIsUserLocked: true,
            candidates: [candidate],
            fetchers: noCallsFetchers
        )
        #expect(lockedAnchorPreloadedOut.outcomes[2] == .unchanged)
        #expect(lockedAnchorPreloadedOut.requestsSent == 0)

        // Offline / providerUnavailable -> unchanged.
        let offlineFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in Issue.record("Unexpected search while offline"); return .init([], didSendRequest: false, providerUnavailable: true) },
            fetchAnchorSeasons: { _ in .init([], didSendRequest: false, providerUnavailable: true) }
        )
        let offlineOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [candidate],
            fetchers: offlineFetchers
        )
        #expect(offlineOut.outcomes[2] == .unchanged)
        #expect(offlineOut.requestsSent == 0)

        // Fetch error -> unchanged.
        let errorFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in Issue.record("Unexpected search after fetch error"); return .init([]) },
            fetchAnchorSeasons: { _ in throw ArtworkOnlineError.network }
        )
        let errorOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [candidate],
            fetchers: errorFetchers
        )
        #expect(errorOut.outcomes[2] == .unchanged)

        // Empty TMDB seasons array (not positive evidence) -> unchanged, no search.
        let emptySeasonsFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in Issue.record("Unexpected search when anchor seasons empty"); return .init([]) },
            fetchAnchorSeasons: { _ in .init([]) }
        )
        let emptyOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [candidate],
            fetchers: emptySeasonsFetchers
        )
        #expect(emptyOut.outcomes[2] == .unchanged)
    }

    @Test func localRejectionCasesMakeZeroRequests() async {
        let zeroRequestFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in Issue.record("Should not search"); return .init([]) },
            fetchAnchorSeasons: { _ in Issue.record("Should not fetch seasons"); return .init([]) }
        )

        // 1. Conventional `S02E01..E12` library -> 0 requests.
        let conventionalFiles = (1...12).map { ep -> SeriesUnitResolver.FolderSeasonUnitFile in
            let parsed = MediaTitleParser.parse(
                name: String(format: "Sky Tale S02E%02d.mkv", ep),
                parents: ["剧集", "（2009）晴空物语", "Season 2"]
            )
            return SeriesUnitResolver.FolderSeasonUnitFile(parsed: parsed)
        }
        let convOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: conventionalFiles)],
            fetchers: zeroRequestFetchers
        )
        #expect(convOut.outcomes[2] == .unchanged)
        #expect(convOut.requestsSent == 0)

        // 2. Mixed explicit `S2` + bare files inside `第二季` -> 0 requests (no partial split).
        var mixedFiles = parsedF1UnitFiles(count: 12)
        let explicitS2 = MediaTitleParser.parse(
            name: "Sky Tale S2 [13][Ma10p_2160p].mkv",
            parents: ["动漫", "（2009）晴空物语", "第二季"]
        )
        mixedFiles.append(.init(parsed: explicitS2))
        let mixedOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: mixedFiles, unit1AlternateTitles: ["Sky Tale"])],
            fetchers: zeroRequestFetchers
        )
        #expect(mixedOut.outcomes[2] == .unchanged)
        #expect(mixedOut.requestsSent == 0)

        // 3. Continuing numbering 14..26 (lowest > 2) -> 0 requests.
        let continuingFiles = (14...26).map { ep in
            SeriesUnitResolver.FolderSeasonUnitFile(episode: ep, seasonFromFolder: true, alternateTitle: "Sky Tale 2")
        }
        let contOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: continuingFiles, unit1AlternateTitles: ["Sky Tale"])],
            fetchers: zeroRequestFetchers
        )
        #expect(contOut.outcomes[2] == .unchanged)
        #expect(contOut.requestsSent == 0)

        // 4. Only 1 distinct episode (two duplicate copies of ep 1) -> 0 requests.
        let dupEp1 = [
            SeriesUnitResolver.FolderSeasonUnitFile(episode: 1, seasonFromFolder: true, alternateTitle: "Sky Tale 2"),
            SeriesUnitResolver.FolderSeasonUnitFile(episode: 1, seasonFromFolder: true, alternateTitle: "Sky Tale 2"),
        ]
        let dupOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: dupEp1, unit1AlternateTitles: ["Sky Tale"])],
            fetchers: zeroRequestFetchers
        )
        #expect(dupOut.outcomes[2] == .unchanged)
        #expect(dupOut.requestsSent == 0)

        // 5. Season 0 and Season 1 are never candidates -> 0 requests.
        let s01Out = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(),
            candidates: [
                .init(anchorKey: "晴空物语|2009", season: 0, files: parsedF1UnitFiles(count: 3)),
                .init(anchorKey: "晴空物语|2009", season: 1, files: parsedF1UnitFiles(count: 3)),
            ],
            fetchers: zeroRequestFetchers
        )
        #expect(s01Out.outcomes[0] == .unchanged)
        #expect(s01Out.outcomes[1] == .unchanged)
        #expect(s01Out.requestsSent == 0)
    }

    @Test func duplicatesExtrasSpecialsToleranceAndNearCountFitWorkAsDecided() async {
        let anchorWithS1 = makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)])
        let fetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "200", title: "晴空物语2", originalTitle: "Sky Tale 2", year: 2013)])
            },
            fetchAnchorSeasons: { id in
                id == "200" ? .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)]) : .init([])
            }
        )

        // Duplicate 1080p + 2160p releases (26 files for 13 distinct eps) + extras (NCOP/NCED) -> distinct count 13 -> split.
        var dupAndExtras = parsedF1UnitFiles(count: 13) + parsedF1UnitFiles(count: 13)
        dupAndExtras.append(.init(episode: nil, seasonFromFolder: true, isExtra: true, alternateTitle: "Sky Tale 2"))
        dupAndExtras.append(.init(episode: nil, seasonFromFolder: true, isExtra: true, alternateTitle: "Sky Tale 2"))
        let dupOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: dupAndExtras, unit1AlternateTitles: ["Sky Tale"])],
            fetchers: fetchers
        )
        if case .split(let match) = dupOut.outcomes[2] {
            #expect(match.providerID == "200")
        } else {
            Issue.record("Expected split with duplicate releases and extras, got \(String(describing: dupOut.outcomes[2]))")
        }

        // Specials tolerance: 16 distinct episodes for 13-ep sequel (+3 tolerance) -> split; 17 -> rejected.
        let sixteenOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: parsedF1UnitFiles(count: 16), unit1AlternateTitles: ["Sky Tale"])],
            fetchers: fetchers
        )
        if case .split = sixteenOut.outcomes[2] {} else {
            Issue.record("Expected split within +3 specials tolerance")
        }

        let seventeenOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: parsedF1UnitFiles(count: 17), unit1AlternateTitles: ["Sky Tale"])],
            fetchers: fetchers
        )
        #expect(seventeenOut.outcomes[2] == .unchanged)

        // Bare files without alt title: exact/near count fit (13 of 13) splits, while only 2 of 13 does NOT split.
        let bareThirteen = (1...13).map { SeriesUnitResolver.FolderSeasonUnitFile(episode: $0, seasonFromFolder: true) }
        let bareThirteenOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: bareThirteen)],
            fetchers: fetchers
        )
        if case .split(let match) = bareThirteenOut.outcomes[2] {
            #expect(match.providerID == "200")
        } else {
            Issue.record("Expected split for bare 13/13 exact count fit")
        }

        let bareTwo = (1...2).map { SeriesUnitResolver.FolderSeasonUnitFile(episode: $0, seasonFromFolder: true) }
        let bareTwoOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: bareTwo)],
            fetchers: fetchers
        )
        #expect(bareTwoOut.outcomes[2] == .unchanged)

        // Alt title identical to unit 1's (does not differ) + only 2 eps -> rejected.
        let sameAlt = (1...2).map { SeriesUnitResolver.FolderSeasonUnitFile(episode: $0, seasonFromFolder: true, alternateTitle: "Sky Tale 2") }
        let sameAltOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: sameAlt, unit1AlternateTitles: ["Sky Tale 2"])],
            fetchers: fetchers
        )
        #expect(sameAltOut.outcomes[2] == .unchanged)
    }

    @Test func step4RejectsSeasonOnlyEntryEarlierYearAndSameID() async {
        let anchorWithS1 = makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)])
        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: parsedF1UnitFiles(count: 13),
            unit1AlternateTitles: ["Sky Tale"]
        )

        // Only season-labelled entry `"晴空物语 第二季"` (no exactNumber) -> rejected.
        let seasonOnlyFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "201", title: "晴空物语 第二季", originalTitle: "Sky Tale 2nd Season", year: 2013)])
            },
            fetchAnchorSeasons: { _ in .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)]) }
        )
        let seasonOnlyOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [candidate],
            fetchers: seasonOnlyFetchers
        )
        #expect(seasonOnlyOut.outcomes[2] == .unchanged)

        // Year earlier than anchorYear - 1 (2007 < 2008) -> rejected by composite year floor.
        let earlierYearFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "200", title: "晴空物语2", originalTitle: "Sky Tale 2", year: 2007)])
            },
            fetchAnchorSeasons: { _ in .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)]) }
        )
        let earlierOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [candidate],
            fetchers: earlierYearFetchers
        )
        #expect(earlierOut.outcomes[2] == .unchanged)

        // Same TMDB ID as anchor ("100") -> rejected.
        let sameIDFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "100", title: "晴空物语2", originalTitle: "Sky Tale 2", year: 2013)])
            },
            fetchAnchorSeasons: { _ in .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)]) }
        )
        let sameIDOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [candidate],
            fetchers: sameIDFetchers
        )
        #expect(sameIDOut.outcomes[2] == .unchanged)
    }

    @Test func step4RejectsFuzzyNearTitleEvenWithExactNumberAndValidCount() async {
        // Sanity check: "Sky Tales 2" vs "Sky Tale 2" has similarity 0.875 (>= 0.85) and exactNumber == true,
        // so both branches of `exactWinner` must enforce identical core (`similarity >= 1 - 1e-9`).
        let comparison = ArtworkTitleMatcher.compare("Sky Tale 2", "Sky Tales 2")
        #expect(comparison?.exactNumber == true)
        #expect(comparison?.similarity == 0.875)

        let anchorWithS1 = makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)])
        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: parsedF1UnitFiles(count: 13),
            unit1AlternateTitles: ["Sky Tale"]
        )

        // Branch 1: fuzzy near-name alone (`"Sky Tales 2"`, right number 2, valid year 2013, 13 episodes) -> rejected.
        let fuzzyOnlyFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "205", title: "Sky Tales 2", originalTitle: "Sky Tales 2", year: 2013)])
            },
            fetchAnchorSeasons: { _ in
                Issue.record("Candidate season fetch must not run for fuzzy near-name match")
                return .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)])
            }
        )
        let fuzzyOnlyOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [candidate],
            fetchers: fuzzyOnlyFetchers
        )
        #expect(fuzzyOnlyOut.outcomes[2] == .unchanged)

        // Branch 2: season entry (similarity 1.0, exactNumber == false) paired with fuzzy near-name (0.875, exactNumber == true) -> rejected.
        let seasonPlusFuzzyFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([
                    UnitSearchCandidate(media: .tv, id: "201", title: "晴空物语 第二季", originalTitle: "Sky Tale 2nd Season", year: 2013),
                    UnitSearchCandidate(media: .tv, id: "205", title: "Sky Tales 2", originalTitle: "Sky Tales 2", year: 2013),
                ])
            },
            fetchAnchorSeasons: { _ in
                Issue.record("Candidate season fetch must not run when only season entry and fuzzy near-name exist")
                return .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)])
            }
        )
        let seasonPlusFuzzyOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [candidate],
            fetchers: seasonPlusFuzzyFetchers
        )
        #expect(seasonPlusFuzzyOut.outcomes[2] == .unchanged)

        // Positive control: Traditional/Simplified script variant folds to identical core (`similarity == 1.0, exactNumber == true`) -> splits.
        let tradExactFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "206", title: "晴空物語2", originalTitle: nil, year: 2013)])
            },
            fetchAnchorSeasons: { id in
                id == "206" ? .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)]) : .init([])
            }
        )
        let tradExactOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchorWithS1,
            candidates: [candidate],
            fetchers: tradExactFetchers
        )
        if case .split(let match) = tradExactOut.outcomes[2] {
            #expect(match.providerID == "206")
        } else {
            Issue.record("Expected exact Traditional-script match to split, got \(String(describing: tradExactOut.outcomes[2]))")
        }
    }

    @Test func step4RejectsCandidateWithoutYearEvenWhenTitleAndCountMatch() async {
        let candidate = SeriesUnitResolver.FolderSeasonUnitCandidate(
            anchorKey: "晴空物语|2009",
            season: 2,
            files: parsedF1UnitFiles(count: 13),
            unit1AlternateTitles: ["Sky Tale"]
        )
        let missingYearFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "200", title: "晴空物语2", originalTitle: "Sky Tale 2", year: nil)])
            },
            fetchAnchorSeasons: { _ in
                Issue.record("Candidate season fetch must not run for a candidate without a year")
                return .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 13)])
            }
        )

        // Dated anchor (2009) + candidate with `year == nil` -> rejected.
        let datedAnchorOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)]),
            candidates: [candidate],
            fetchers: missingYearFetchers
        )
        #expect(datedAnchorOut.outcomes[2] == .unchanged)

        // Undated anchor + candidate with `year == nil` -> still rejected (missing year is not positive evidence).
        let undatedAnchorOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(
                seriesKey: "晴空物语",
                folderYear: nil,
                tmdbYear: nil,
                tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)]
            ),
            candidates: [.init(
                anchorKey: "晴空物语",
                season: 2,
                files: parsedF1UnitFiles(count: 13),
                unit1AlternateTitles: ["Sky Tale"]
            )],
            fetchers: missingYearFetchers
        )
        #expect(undatedAnchorOut.outcomes[2] == .unchanged)
    }

    @Test func lockedAndStickyExistingDecisionsRespectRules() async {
        let files = parsedF1UnitFiles(count: 13)
        let noCallsFetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in Issue.record("Existing decision must not trigger search"); return .init([]) },
            fetchAnchorSeasons: { _ in Issue.record("Existing decision must not trigger season fetch"); return .init([]) }
        )

        // Locked merge wins with 0 requests.
        let lockedMerge = SeriesUnitDecision(anchorKey: "晴空物语|2009", season: 2, decision: .merge, userLocked: true)
        let mergeOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26)]),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: files, unit1AlternateTitles: ["Sky Tale"], existingDecision: lockedMerge)],
            fetchers: noCallsFetchers
        )
        #expect(mergeOut.outcomes[2] == .keepExisting)
        #expect(mergeOut.requestsSent == 0)

        // Locked split wins even if anchor TMDB now lists season 2.
        let lockedSplit = SeriesUnitDecision(
            anchorKey: "晴空物语|2009", season: 2, decision: .split,
            provider: ArtworkService.tmdb.rawValue, providerID: "200", media: .tv,
            matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: true
        )
        let lockedSplitOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26), TMDBSeasonSummary(seasonNumber: 2, episodeCount: 13)]),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: files, unit1AlternateTitles: ["Sky Tale"], existingDecision: lockedSplit)],
            fetchers: noCallsFetchers
        )
        #expect(lockedSplitOut.outcomes[2] == .keepExisting)
        #expect(lockedSplitOut.requestsSent == 0)

        // Unlocked split is sticky when anchor seasons are unknown/offline/expired (0 requests, never reverts).
        let unlockedSplit = SeriesUnitDecision(
            anchorKey: "晴空物语|2009", season: 2, decision: .split,
            provider: ArtworkService.tmdb.rawValue, providerID: "200", media: .tv,
            matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: false
        )
        let stickyOfflineOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(tmdbSeasons: []),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: files, unit1AlternateTitles: ["Sky Tale"], existingDecision: unlockedSplit)],
            fetchers: noCallsFetchers
        )
        #expect(stickyOfflineOut.outcomes[2] == .keepExisting)
        #expect(stickyOfflineOut.requestsSent == 0)

        // Unlocked split reverts ONLY on a fresh positive contrary TMDB season list containing N.
        let revertOut = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: makeAnchor(tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26), TMDBSeasonSummary(seasonNumber: 2, episodeCount: 13)]),
            candidates: [.init(anchorKey: "晴空物语|2009", season: 2, files: files, unit1AlternateTitles: ["Sky Tale"], existingDecision: unlockedSplit)],
            fetchers: noCallsFetchers
        )
        #expect(revertOut.outcomes[2] == .revertUnlockedSplit)
        #expect(revertOut.requestsSent == 0)
    }

    @Test func fullRowSetHandlesUnitsLargerThan16FilesWithoutTruncation() async {
        // 24 episodes in unit 2 (exceeding 16-file `ArtworkIdentifier.maximumItems`) against a 24-ep sequel entry.
        let fetchers = UnitResolverFetchers(
            searchTMDB: { _, _ in
                .init([UnitSearchCandidate(media: .tv, id: "240", title: "星环战记2", originalTitle: "Star Ring 2", year: 2014)])
            },
            fetchAnchorSeasons: { id in
                id == "240" ? .init([TMDBSeasonSummary(seasonNumber: 1, episodeCount: 24)]) : .init([])
            }
        )
        let files24 = (1...24).map { SeriesUnitResolver.FolderSeasonUnitFile(episode: $0, seasonFromFolder: true) }
        let anchor = makeAnchor(
            seriesKey: "星环战记|2011",
            folderTitle: "星环战记",
            folderYear: 2011,
            tmdbTitle: "星环战记",
            tmdbOriginalTitle: "Star Ring",
            tmdbYear: 2011,
            tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 24)],
            tmdbID: "140"
        )
        let output = await SeriesUnitResolver.resolveFolderSeasonUnits(
            anchor: anchor,
            candidates: [.init(anchorKey: "星环战记|2011", season: 2, files: files24)],
            fetchers: fetchers
        )
        if case .split(let match) = output.outcomes[2] {
            #expect(match.providerID == "240")
        } else {
            Issue.record("Expected split for 24-file unit without 16-file truncation, got \(String(describing: output.outcomes[2]))")
        }
    }
}
