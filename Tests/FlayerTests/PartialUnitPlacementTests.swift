import Foundation
import Testing
@testable import Flayer

@Suite("Partial Unit Placements (BE3 Part 4)")
struct PartialUnitPlacementTests {
    private static let epoch = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeAnchor(seasons: [TMDBSeasonSummary] = []) -> SeriesUnitResolver.AnchorContext {
        SeriesUnitResolver.AnchorContext(
            seriesKey: "时轨之门|2011",
            folderTitle: "时轨之门",
            folderYear: 2011,
            tmdbTitle: "时轨之门",
            tmdbOriginalTitle: "Chrono Gate",
            tmdbYear: 2011,
            tmdbSeasons: seasons
        )
    }

    private func makeTwelveEpisodeUnit(folderName: String = "外传篇") -> TitleDetailDiscoveredUnit {
        let folderURL = URL(fileURLWithPath: "/private/fixture/动漫/（2011）时轨之门/\(folderName)", isDirectory: true)
        let files: [TitleDetailFile] = (1...12).map { ep in
            let name = String(format: "Chrono Gate Side [%02d].mkv", ep)
            return TitleDetailFile(
                id: Int64(ep),
                url: folderURL.appendingPathComponent(name),
                title: name,
                season: nil,
                episode: ep,
                duration: 1440
            )
        }
        return TitleDetailDiscoveredUnit(
            key: folderName,
            folderName: folderName,
            folderURL: folderURL,
            isWeakUnit: false,
            compositeTitle: "时轨之门 \(folderName)",
            compositeKey: "时轨之门\(folderName)",
            anchorTitle: "时轨之门",
            anchorYear: 2011,
            files: files,
            classification: .episodeLike
        )
    }

    // MARK: - Three failing-first tests for partial placements

    @Test func singleStandaloneFileDoesNotHideWholeTwelveEpisodeUnit() {
        let unit = makeTwelveEpisodeUnit(folderName: "外传篇")
        let placedFile = unit.files[0]
        let placements: [String: MediaPlacementRecord] = [
            placedFile.url.path: MediaPlacementRecord(
                path: placedFile.url.path,
                role: .standalone,
                seriesKey: nil,
                tmdbRef: nil,
                updatedAt: Self.epoch
            )
        ]

        let offline = SeriesUnitResolver.resolveOffline(
            units: [unit],
            anchor: makeAnchor(),
            placementsByPath: placements,
            artworkRecords: [:],
            onlineMatchCache: [:],
            movieCandidates: [],
            seriesMedianEpisodeSeconds: 1440,
            now: Self.epoch
        )

        #expect(offline.resolved[unit.key] != .excludedStandalone)
        let pending = offline.needsCompositeSearch.first(where: { $0.key == unit.key })
        #expect(pending != nil)
        #expect(pending?.files.count == 11)
        #expect(pending?.files.contains(where: { $0.url == placedFile.url }) == false)
        #expect(offline.effectiveUnits[unit.key]?.files.count == 11)
        #expect(offline.extractedPlacedFiles.count == 1)
        #expect(offline.extractedPlacedFiles.first?.file.url == placedFile.url)
        #expect(offline.extractedPlacedFiles.first?.placement.role == .standalone)

        // With an anchor season matching the folder name, the remaining 11 files resolve as if the placed file were absent.
        let arcUnit = makeTwelveEpisodeUnit(folderName: "暗影篇")
        let arcPlaced = arcUnit.files[0]
        let arcOffline = SeriesUnitResolver.resolveOffline(
            units: [arcUnit],
            anchor: makeAnchor(seasons: [
                TMDBSeasonSummary(seasonNumber: 1, name: "第一季", overview: nil, airDate: "2011-04-06", episodeCount: 24, poster: nil),
                TMDBSeasonSummary(seasonNumber: 2, name: "暗影篇", overview: nil, airDate: "2012-04-06", episodeCount: 12, poster: nil),
            ]),
            placementsByPath: [arcPlaced.url.path: MediaPlacementRecord(path: arcPlaced.url.path, role: .standalone, updatedAt: Self.epoch)],
            artworkRecords: [:],
            onlineMatchCache: [:],
            movieCandidates: [],
            seriesMedianEpisodeSeconds: 1440,
            now: Self.epoch
        )
        #expect(arcOffline.resolved[arcUnit.key] == .anchorSeason(2))
        #expect(arcOffline.effectiveUnits[arcUnit.key]?.files.count == 11)
        #expect(arcOffline.extractedPlacedFiles.count == 1)
    }

    @Test func singleFilmPlacementDoesNotTurnWholeTwelveEpisodeUnitIntoFilm() {
        let unit = makeTwelveEpisodeUnit(folderName: "外传篇")
        let placedFile = unit.files[0]
        let placements: [String: MediaPlacementRecord] = [
            placedFile.url.path: MediaPlacementRecord(
                path: placedFile.url.path,
                role: .film,
                seriesKey: "时轨之门|2011",
                tmdbRef: "7001",
                updatedAt: Self.epoch
            )
        ]

        let offline = SeriesUnitResolver.resolveOffline(
            units: [unit],
            anchor: makeAnchor(),
            placementsByPath: placements,
            artworkRecords: [:],
            onlineMatchCache: [:],
            movieCandidates: [],
            seriesMedianEpisodeSeconds: 1440,
            now: Self.epoch
        )

        if case .filmMovie = offline.resolved[unit.key] {
            Issue.record("A single file placed as .film must not resolve the whole 12-episode unit as .filmMovie")
        }
        if case .filmTV = offline.resolved[unit.key] {
            Issue.record("A single file placed as .film must not resolve the whole 12-episode unit as .filmTV")
        }
        let pending = offline.needsCompositeSearch.first(where: { $0.key == unit.key })
        #expect(pending != nil)
        #expect(pending?.files.count == 11)
        #expect(pending?.files.contains(where: { $0.url == placedFile.url }) == false)
        #expect(offline.effectiveUnits[unit.key]?.files.count == 11)
        #expect(offline.extractedPlacedFiles.count == 1)
        #expect(offline.extractedPlacedFiles.first?.placement.role == .film)
        #expect(offline.extractedPlacedFiles.first?.placement.tmdbRef == "7001")
        #expect(offline.claimedMovieIDs.contains("7001"))
    }

    @Test func singleSpecialPlacementDoesNotTurnWholeTwelveEpisodeUnitIntoSpecial() {
        let unit = makeTwelveEpisodeUnit(folderName: "外传篇")
        let placedFile = unit.files[0]
        let placements: [String: MediaPlacementRecord] = [
            placedFile.url.path: MediaPlacementRecord(
                path: placedFile.url.path,
                role: .special,
                seriesKey: "时轨之门|2011",
                tmdbRef: "3",
                updatedAt: Self.epoch
            )
        ]

        let offline = SeriesUnitResolver.resolveOffline(
            units: [unit],
            anchor: makeAnchor(),
            placementsByPath: placements,
            artworkRecords: [:],
            onlineMatchCache: [:],
            movieCandidates: [],
            seriesMedianEpisodeSeconds: 1440,
            now: Self.epoch
        )

        if case .anchorSpecial = offline.resolved[unit.key] {
            Issue.record("A single file placed as .special must not resolve the whole 12-episode unit as .anchorSpecial")
        }
        let pending = offline.needsCompositeSearch.first(where: { $0.key == unit.key })
        #expect(pending != nil)
        #expect(pending?.files.count == 11)
        #expect(pending?.files.contains(where: { $0.url == placedFile.url }) == false)
        #expect(offline.effectiveUnits[unit.key]?.files.count == 11)
        #expect(offline.extractedPlacedFiles.count == 1)
        #expect(offline.extractedPlacedFiles.first?.placement.role == .special)
        #expect(offline.extractedPlacedFiles.first?.placement.tmdbRef == "3")
    }

    // MARK: - Conventional cases that must not change

    @Test func everyFilePlacedAsStandaloneFilmOrSpecialStillResolvesWholeUnit() {
        let unit = makeTwelveEpisodeUnit(folderName: "外传篇")

        // All 12 standalone -> whole unit excluded.
        let allStandalone = Dictionary(uniqueKeysWithValues: unit.files.map { file in
            (file.url.path, MediaPlacementRecord(path: file.url.path, role: .standalone, updatedAt: Self.epoch))
        })
        let outStandalone = SeriesUnitResolver.resolveOffline(
            units: [unit], anchor: makeAnchor(), placementsByPath: allStandalone,
            artworkRecords: [:], onlineMatchCache: [:], movieCandidates: [], now: Self.epoch
        )
        #expect(outStandalone.resolved[unit.key] == .excludedStandalone)
        #expect(outStandalone.needsCompositeSearch.isEmpty)
        #expect(outStandalone.extractedPlacedFiles.isEmpty)

        // Two-part film folder where every file carries the same `.film` tmdbRef -> whole unit filmMovie.
        let filmFolder = URL(fileURLWithPath: "/private/fixture/动漫/（2011）时轨之门/雾港的回声", isDirectory: true)
        let filmFiles = [
            TitleDetailFile(id: 101, url: filmFolder.appendingPathComponent("Harbor Echo CD1.mkv"), title: "CD1", duration: 3200),
            TitleDetailFile(id: 102, url: filmFolder.appendingPathComponent("Harbor Echo CD2.mkv"), title: "CD2", duration: 3100),
        ]
        let filmUnit = TitleDetailDiscoveredUnit(
            key: "雾港的回声", folderName: "雾港的回声", folderURL: filmFolder, isWeakUnit: false,
            compositeTitle: "时轨之门 雾港的回声", compositeKey: "时轨之门雾港的回声",
            anchorTitle: "时轨之门", anchorYear: 2011, files: filmFiles, classification: .filmLike
        )
        let allFilm = Dictionary(uniqueKeysWithValues: filmFiles.map { file in
            (file.url.path, MediaPlacementRecord(path: file.url.path, role: .film, seriesKey: "时轨之门|2011", tmdbRef: "7001", updatedAt: Self.epoch))
        })
        let outFilm = SeriesUnitResolver.resolveOffline(
            units: [filmUnit], anchor: makeAnchor(), placementsByPath: allFilm,
            artworkRecords: [:], onlineMatchCache: [:], movieCandidates: [], now: Self.epoch
        )
        if case .filmMovie(_, let id, _, _, _, _, _, let locked) = outFilm.resolved[filmUnit.key] {
            #expect(id == "7001")
            #expect(locked == true)
        } else {
            Issue.record("Expected all-placed film unit to resolve to .filmMovie 7001")
        }
        #expect(outFilm.extractedPlacedFiles.isEmpty)

        // Single-file special folder placed as `.special` with tmdbRef -> whole unit anchorSpecial.
        let spFolder = URL(fileURLWithPath: "/private/fixture/动漫/（2011）时轨之门/边界上的回响", isDirectory: true)
        let spFile = TitleDetailFile(id: 201, url: spFolder.appendingPathComponent("Echo.mkv"), title: "Echo", duration: 600)
        let spUnit = TitleDetailDiscoveredUnit(
            key: "边界上的回响", folderName: "边界上的回响", folderURL: spFolder, isWeakUnit: false,
            compositeTitle: "时轨之门 边界上的回响", compositeKey: "时轨之门边界上的回响",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [spFile], classification: .filmLike
        )
        let allSpecial: [String: MediaPlacementRecord] = [
            spFile.url.path: MediaPlacementRecord(path: spFile.url.path, role: .special, seriesKey: "时轨之门|2011", tmdbRef: "5", updatedAt: Self.epoch)
        ]
        let outSpecial = SeriesUnitResolver.resolveOffline(
            units: [spUnit], anchor: makeAnchor(), placementsByPath: allSpecial,
            artworkRecords: [:], onlineMatchCache: [:], movieCandidates: [], now: Self.epoch
        )
        #expect(outSpecial.resolved[spUnit.key] == .anchorSpecial(episodeNumber: 5))
        #expect(outSpecial.extractedPlacedFiles.isEmpty)
    }

    @Test func noFilePlacedResolvesUnchanged() {
        let unit = makeTwelveEpisodeUnit(folderName: "暗影篇")
        let anchor = makeAnchor(seasons: [
            TMDBSeasonSummary(seasonNumber: 1, name: "第一季", overview: nil, airDate: "2011-04-06", episodeCount: 24, poster: nil),
            TMDBSeasonSummary(seasonNumber: 2, name: "暗影篇", overview: nil, airDate: "2012-04-06", episodeCount: 12, poster: nil),
        ])
        let out = SeriesUnitResolver.resolveOffline(
            units: [unit], anchor: anchor, placementsByPath: [:],
            artworkRecords: [:], onlineMatchCache: [:], movieCandidates: [], now: Self.epoch
        )
        #expect(out.resolved[unit.key] == .anchorSeason(2))
        #expect(out.needsCompositeSearch.isEmpty)
        #expect(out.effectiveUnits.isEmpty)
        #expect(out.extractedPlacedFiles.isEmpty)
    }

    @Test func conflictingOrMixedPlacementsExtractEachFileIndividually() {
        let folder = URL(fileURLWithPath: "/private/fixture/动漫/（2011）时轨之门/合集文件夹", isDirectory: true)
        let f1 = TitleDetailFile(id: 301, url: folder.appendingPathComponent("Part A.mkv"), title: "Part A", duration: 5400)
        let f2 = TitleDetailFile(id: 302, url: folder.appendingPathComponent("Part B.mkv"), title: "Part B", duration: 5500)
        let unit = TitleDetailDiscoveredUnit(
            key: "合集文件夹", folderName: "合集文件夹", folderURL: folder, isWeakUnit: false,
            compositeTitle: "时轨之门 合集文件夹", compositeKey: "时轨之门合集文件夹",
            anchorTitle: "时轨之门", anchorYear: 2011, files: [f1, f2], classification: .filmLike
        )

        // Two distinct film TMDB IDs -> neither swallows the other; both are extracted.
        let distinctFilms: [String: MediaPlacementRecord] = [
            f1.url.path: MediaPlacementRecord(path: f1.url.path, role: .film, seriesKey: "时轨之门|2011", tmdbRef: "7001", updatedAt: Self.epoch),
            f2.url.path: MediaPlacementRecord(path: f2.url.path, role: .film, seriesKey: "时轨之门|2011", tmdbRef: "7002", updatedAt: Self.epoch),
        ]
        let outDistinctFilms = SeriesUnitResolver.resolveOffline(
            units: [unit], anchor: makeAnchor(), placementsByPath: distinctFilms,
            artworkRecords: [:], onlineMatchCache: [:], movieCandidates: [], now: Self.epoch
        )
        #expect(outDistinctFilms.resolved[unit.key] == nil)
        #expect(outDistinctFilms.needsCompositeSearch.isEmpty)
        #expect(outDistinctFilms.effectiveUnits[unit.key]?.files.isEmpty == true)
        #expect(outDistinctFilms.extractedPlacedFiles.count == 2)
        #expect(outDistinctFilms.claimedMovieIDs.contains("7001"))
        #expect(outDistinctFilms.claimedMovieIDs.contains("7002"))

        // Two distinct special episode numbers -> both extracted individually.
        let distinctSpecials: [String: MediaPlacementRecord] = [
            f1.url.path: MediaPlacementRecord(path: f1.url.path, role: .special, seriesKey: "时轨之门|2011", tmdbRef: "1", updatedAt: Self.epoch),
            f2.url.path: MediaPlacementRecord(path: f2.url.path, role: .special, seriesKey: "时轨之门|2011", tmdbRef: "2", updatedAt: Self.epoch),
        ]
        let outDistinctSpecials = SeriesUnitResolver.resolveOffline(
            units: [unit], anchor: makeAnchor(), placementsByPath: distinctSpecials,
            artworkRecords: [:], onlineMatchCache: [:], movieCandidates: [], now: Self.epoch
        )
        #expect(outDistinctSpecials.resolved[unit.key] == nil)
        #expect(outDistinctSpecials.effectiveUnits[unit.key]?.files.isEmpty == true)
        #expect(outDistinctSpecials.extractedPlacedFiles.count == 2)
    }

    @Test @MainActor func detailModelMovesOnlyPlacedFileOutOfTwelveEpisodeUnit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-part4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let seriesRoot = dir.appendingPathComponent("动漫/（2011）时轨之门", isDirectory: true)
        let s01Dir = seriesRoot.appendingPathComponent("Season 1", isDirectory: true)
        let sideDir = seriesRoot.appendingPathComponent("外传篇", isDirectory: true)
        try FileManager.default.createDirectory(at: s01Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sideDir, withIntermediateDirectories: true)

        let s01File = s01Dir.appendingPathComponent("Chrono Gate S01E01.mkv")
        FileManager.default.createFile(atPath: s01File.path, contents: Data(repeating: 0, count: 512))
        var sideFiles: [URL] = []
        for ep in 1...12 {
            let file = sideDir.appendingPathComponent(String(format: "Chrono Gate Side [%02d].mkv", ep))
            FileManager.default.createFile(atPath: file.path, contents: Data(repeating: 0, count: 512))
            sideFiles.append(file)
        }

        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let src1 = MediaSource(url: s01File, kind: .file, title: s01File.lastPathComponent)
        _ = library.setWatched([src1], watched: false, persistHistory: true)
        library.saveResumePosition(source: src1, seconds: 100, duration: 1440)
        let id1 = try #require(library.item(for: s01File)?.id)
        try store.saveIdentity(MediaIdentityRecord(mediaID: id1, parsed: MediaTitleParser.parse(url: s01File)))

        // Seed online match cache for the side-story unit so it resolves offline as a related TV group.
        try store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: "时轨之门外传篇",
            kind: "series",
            provider: ArtworkService.tmdb.rawValue,
            providerID: "9102",
            matchedTitle: "时轨之门 外传篇",
            matchedYear: 2018,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "series",
            isMiss: false,
            fetchedAt: Self.epoch,
            expiresAt: Date().addingTimeInterval(86_400 * 7)
        ))

        let preferences = FlayerPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = false
        let home = FlayerHomeService(
            library: library,
            preferences: preferences,
            online: nil,
            builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0),
            isPassive: false,
            opener: { _ in }
        )
        defer {
            home.model.reader.close()
            store.close()
            library.close()
        }
        home.applyPreferences()
        await home.settled()
        let title = HomeTitle(
            key: "时轨之门|2011",
            memberKeys: ["时轨之门|2011"],
            displayTitle: "时轨之门",
            kind: .series,
            guess: .series,
            year: 2011,
            items: [HomeItem(id: id1, url: s01File, title: s01File.lastPathComponent, season: 1, episode: 1, duration: 1440, resumePosition: 100, watched: false, lastPlayed: Date())],
            resumeItem: HomeItem(id: id1, url: s01File, title: s01File.lastPathComponent, season: 1, episode: 1, duration: 1440, resumePosition: 100, watched: false, lastPlayed: Date()),
            lastPlayed: Date(),
            progress: 0.1,
            isFinished: false,
            isUnfinished: true,
            remainingSeconds: 1340,
            caption: .episode(season: 1, episode: 1),
            canReveal: true
        )

        // 1. Place file 1 as standalone -> only file 1 is hidden; 11 remain in related group.
        let sideFile0Path = sideFiles[0].standardizedFileURL.path
        try store.setPlacement(path: sideFile0Path, role: .standalone, persistHistory: true)
        let model1 = TitleDetailModel(title: title, home: home)
        await model1.run()
        let related1 = try #require(model1.local.relatedSeries.first(where: { $0.folderName == "外传篇" }))
        #expect(related1.episodes.count == 11)
        #expect(related1.episodes.contains(where: { $0.url.standardizedFileURL == sideFiles[0].standardizedFileURL }) == false)

        // 2. Change file 1 placement to `.film` (tmdbRef 7001) -> file 1 becomes a film row; 11 remain in related group.
        try store.setPlacement(path: sideFile0Path, role: .film, seriesKey: title.key, tmdbRef: "7001", persistHistory: true)
        let model2 = TitleDetailModel(title: title, home: home)
        await model2.run()
        let related2 = try #require(model2.local.relatedSeries.first(where: { $0.folderName == "外传篇" }))
        #expect(related2.episodes.count == 11)
        #expect(model2.sortedFilms.contains(where: { $0.file.url.standardizedFileURL == sideFiles[0].standardizedFileURL && $0.lockedTMDBMovieID == "7001" }))

        // 3. Change file 1 placement to `.special` (tmdbRef 3) -> file 1 moves to Season 0; 11 remain in related group.
        try store.setPlacement(path: sideFile0Path, role: .special, seriesKey: title.key, tmdbRef: "3", persistHistory: true)
        let model3 = TitleDetailModel(title: title, home: home)
        await model3.run()
        let related3 = try #require(model3.local.relatedSeries.first(where: { $0.folderName == "外传篇" }))
        #expect(related3.episodes.count == 11)
        let specials = try #require(model3.local.seasons.first(where: { $0.id == .specials }))
        #expect(specials.episodes.contains(where: { $0.url.standardizedFileURL == sideFiles[0].standardizedFileURL && $0.manualPlacement?.tmdbRef == "3" }))
    }
}
