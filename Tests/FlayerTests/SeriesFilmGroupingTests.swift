import Foundation
import Testing
@testable import Flayer

@Suite("Series films and matched-title display")
struct SeriesFilmGroupingTests {
    @MainActor
    @Test func manuallyMatchedUnparsedFilmUpdatesHomeTileDetailKindAndSingleFileRow() async throws {
        let rig = try HomeLibraryRig(label: "matched-title-display")
        defer { rig.finish() }
        let file = try rig.insert("【Ⅰ 起源】【01】.mkv", daysAgo: 1, duration: 8100, position: 1200)
        let store = try #require(rig.library.artworkStore)
        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL)
        defer { reader.close() }

        let builder = HomeModelBuilder(fileExists: { _ in true })
        let beforeRows = reader.rows()
        #expect(reader.queryCount == 1)
        let beforeTitle = try #require(builder.build(rows: beforeRows).allTitles.first)
        #expect(beforeTitle.displayTitle == "【Ⅰ 起源】【01】")
        #expect(beforeTitle.key.hasPrefix("untitled-"))

        // Lock a manual movie match and ensure media_identity exists (as FlayerHomeService.choose does).
        try store.lockMatch(
            key: beforeTitle.key,
            provider: "tmdb",
            providerID: "9001",
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [16, 878]),
            matchedTitle: "星环战记 Ⅰ 起源",
            matchedYear: 2017
        )
        let resolver = try #require(rig.library.artworkResolver)
        await resolver.ensureIdentities(for: beforeTitle.artworkItems, key: beforeTitle.key)

        let afterRows = reader.rows()
        #expect(reader.queryCount == 2, "still one SQL query per HomeLibraryReader.rows() call")
        let afterTitle = try #require(builder.build(rows: afterRows).allTitles.first)
        #expect(afterTitle.key == beforeTitle.key, "existing untitled- key stays stable so locked poster stays valid")
        #expect(afterTitle.displayTitle == "星环战记 Ⅰ 起源")
        #expect(afterTitle.year == 2017)
        #expect(afterTitle.caption == .year(2017))

        // Detail page resolves kind = .film (not .other) and uses the matched title on the single file row.
        let detailReader = TitleDetailLocalReader(databaseURL: rig.library.databaseURL, fileExists: { _ in true })
        let local = detailReader.read(title: afterTitle, posterFile: nil)
        #expect(local.kind == .film)
        #expect(local.displayTitle == "星环战记 Ⅰ 起源")
        #expect(local.matchedTitle == "星环战记 Ⅰ 起源")
        let fileRowsOffline = TitleDetailFiles.rows(local: local, missing: [])
        #expect(fileRowsOffline.count == 1 && fileRowsOffline[0].name == "星环战记 Ⅰ 起源")
        var tmdb = TMDBTitleDetails()
        tmdb.title = "星环战记 I：起源"
        let fileRowsOnline = TitleDetailFiles.rows(local: local, tmdb: tmdb, missing: [])
        #expect(fileRowsOnline.count == 1 && fileRowsOnline[0].name == "星环战记 I：起源")

        // Multi-file films keep distinct file names so cuts/discs stay distinguishable.
        let multiLocal = TitleDetailLocal(
            titleKey: afterTitle.key,
            displayTitle: "星环战记 Ⅰ 起源",
            year: 2017,
            kind: .film,
            files: [
                TitleDetailFile(id: 1, url: file.url, title: "【Ⅰ 起源】【01】"),
                TitleDetailFile(id: 2, url: rig.root.appendingPathComponent("【Ⅰ 起源】【01】-导演剪辑版.mkv"), title: "导演剪辑版"),
            ],
            matchedTitle: "星环战记 Ⅰ 起源",
            fileExists: { _ in true }
        )
        let multiRows = TitleDetailFiles.rows(local: multiLocal, tmdb: tmdb, missing: [])
        #expect(multiRows.map(\.name) == ["【Ⅰ 起源】【01】.mkv", "【Ⅰ 起源】【01】-导演剪辑版.mkv"])

        // Drive detail pages never apply the Home matched-title file-row override.
        let driveLocal = TitleDetailLocal(
            titleKey: "drive-film",
            displayTitle: "星环战记 Ⅰ 起源",
            year: 2017,
            kind: .film,
            files: [TitleDetailFile(id: 1, url: URL(string: "https://drive.example.invalid/raw.mkv")!, title: "raw.mkv")],
            isDrive: true,
            matchedTitle: "星环战记 Ⅰ 起源"
        )
        #expect(TitleDetailFiles.rows(local: driveLocal, tmdb: tmdb, missing: []).first?.name == "raw.mkv")

        // Reverting restores the original raw display name.
        try await resolver.restoreAutomatic(forKey: beforeTitle.key)
        let revertedTitle = try #require(builder.build(rows: reader.rows()).allTitles.first)
        #expect(revertedTitle.displayTitle == "【Ⅰ 起源】【01】")
        #expect(revertedTitle.year == nil)
    }

    @Test func automaticUnlockedOnlineMatchDoesNotOverrideDisplayTitle() {
        let identity = HomeIdentity(
            title: "Star Ring",
            year: 2006,
            season: 1,
            episode: 1,
            kind: .episode,
            guess: .anime,
            seriesKey: "starring|2006",
            userLocked: false,
            matchedTitle: "星环战记",
            matchedYear: 2006,
            artworkSource: .online,
            provider: "tmdb",
            providerID: "501"
        )
        let row = HomeMediaRow(
            mediaID: 1,
            url: URL(fileURLWithPath: "/private/fixture/Star Ring (2006)/S01/Star Ring S01E01.mkv"),
            libraryTitle: "Star Ring S01E01",
            duration: 1440,
            lastPlayed: Date(timeIntervalSince1970: 1_800_000_000),
            resumePosition: 300,
            identity: identity
        )
        let title = HomeModelBuilder(fileExists: { _ in true }).build(rows: [row]).allTitles[0]
        #expect(title.displayTitle == "Star Ring", "display override applies only when userLocked is true")
    }

    // MARK: Stage 3 — Membership rules, guards, precedence, Home caption & resume

    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func row(
        _ id: Int64,
        path: String,
        daysAgo: Double,
        duration: Double = 1440,
        position: Double = 0,
        watched: Bool = false,
        identity: HomeIdentity? = nil,
        placement: MediaPlacementRecord? = nil
    ) -> HomeMediaRow {
        let url = path.contains("://") ? URL(string: path)! : URL(fileURLWithPath: path)
        let title = url.deletingPathExtension().lastPathComponent
        return HomeMediaRow(
            mediaID: id,
            url: url,
            libraryTitle: title,
            duration: duration,
            lastPlayed: Self.epoch.addingTimeInterval(-daysAgo * 86_400),
            resumePosition: position,
            watched: watched,
            identity: identity,
            placement: placement
        )
    }

    @Test func filmsFolderNameMatchingCoversVariantsAndRejectsNonFilmFolders() {
        for valid in [
            "剧场版", "剧场版合集", "劇場版", "劇場版合集", "电影", "電影", "电影版", "電影版",
            "Movie", "Movies", "Film", "Films", "The Movie", "THE MOVIES",
            "Movies (2017-2019)", "剧场版 (2017)", "（2018）剧场版合集",
            "Movie Collection", "Movies Collection", "Films 合集", "剧场版 Collection",
        ] {
            #expect(SeriesFilmRules.isFilmsFolderName(valid), "\(valid) should be recognized as a films folder")
        }
        for invalid in ["S01", "Season 1", "Specials", "OVA", "Bonus", "Extras", "Downloads", "动漫", "星环战记 剧场版"] {
            #expect(!SeriesFilmRules.isFilmsFolderName(invalid), "\(invalid) must not be recognized as a bare films folder")
        }
    }

    @Test func ownersRealLayoutFoldsHandMatchedFilmIntoSeriesOnLocalAndDrive() throws {
        let animeFacts = PosterContentFacts(media: .tv, genreIDs: [16, 878])
        let movieFacts = PosterContentFacts(media: .movie, genreIDs: [16, 878])
        let epIdentity = HomeIdentity(
            title: "星环战记", year: 2006, season: 1, episode: 1, kind: .episode, guess: .anime,
            seriesKey: "星环战记|2006", userLocked: false, matchedTitle: "星环战记", matchedYear: 2006,
            artworkSource: .online, provider: "tmdb", providerID: "500", contentFacts: animeFacts
        )
        let filmIdentity = HomeIdentity(
            title: "【Ⅰ 起源】【01】", year: nil, kind: .unknown, guess: .unknown,
            seriesKey: "untitled-a1b2c3", userLocked: true, matchedTitle: "星环战记 Ⅰ 起源", matchedYear: 2017,
            artworkSource: .online, provider: "tmdb", providerID: "9001", contentFacts: movieFacts
        )

        // Local layout: 动漫/（2006）星环战记/S01/ + 剧场版合集/ + ignored deeper subfolder.
        let localRows = [
            row(1, path: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【01】.mkv", daysAgo: 2, duration: 1440, watched: true, identity: epIdentity),
            row(2, path: "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv", daysAgo: 1, duration: 8100, position: 3200, identity: filmIdentity),
            row(3, path: "/private/fixture/动漫/（2006）星环战记/剧场版合集/特典花絮/clip.mkv", daysAgo: 3, duration: 300, watched: true),
        ]
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { $0.scheme == "https" })
        let localModel = builder.build(rows: localRows.sorted { $0.lastPlayed > $1.lastPlayed })
        // Series tile + standalone clip (deeper subfolder is NOT absorbed into memberFilms).
        #expect(localModel.allTitles.count == 2)
        let series = try #require(localModel.allTitles.first { $0.kind == .series })
        #expect(series.displayTitle == "星环战记")
        #expect(series.memberFilms.count == 1)
        let member = series.memberFilms[0]
        #expect(!member.isManual)
        #expect(member.title.key == "untitled-a1b2c3", "locked film key stays intact")
        #expect(member.title.displayTitle == "星环战记 Ⅰ 起源")
        // Resumable film played more recently than any resumable episode drives Home caption & resume.
        #expect(series.isUnfinished && !series.isFinished)
        #expect(series.resumesMemberFilmKey == "untitled-a1b2c3")
        #expect(series.resumeItem.id == 2)
        #expect(series.caption == .seriesFilm(title: "星环战记 Ⅰ 起源"))
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(series.captionText == "剧场版 · 星环战记 Ⅰ 起源")
        }
        // Series artworkItems stays strictly episode-only so member film never corrupts media_identity.
        #expect(series.artworkItems.map(\.mediaID) == [1])
        #expect(series.mediaIDs == [1])
        #expect(series.allMediaIDsWithFilms == [1, 2])
        #expect(localModel.memberFilm(forKey: "untitled-a1b2c3")?.series.key == series.key)

        // Remote drive layout with percent-encoded Chinese folder names works identically.
        let driveEp = "https://nas.example.invalid/dav/%E5%8A%A8%E6%BC%AB/%EF%BC%882006%EF%BC%89%E6%98%9F%E7%8E%AF%E6%88%98%E8%AE%B0/S01/%E3%80%90S01%E3%80%91%E3%80%9001%E3%80%91.mkv"
        let driveFilm = "https://nas.example.invalid/dav/%E5%8A%A8%E6%BC%AB/%EF%BC%882006%EF%BC%89%E6%98%9F%E7%8E%AF%E6%88%98%E8%AE%B0/%E5%89%A7%E5%9C%BA%E7%89%88%E5%90%88%E9%9B%86/%E3%80%90%E2%85%A0%20%E8%B5%B7%E6%BA%90%E3%80%91%E3%80%9001%E3%80%91.mkv"
        let driveModel = builder.build(rows: [
            row(10, path: driveFilm, daysAgo: 1, duration: 8100, watched: true),
            row(11, path: driveEp, daysAgo: 2, duration: 1440, watched: true, identity: epIdentity),
        ])
        #expect(driveModel.allTitles.count == 1)
        #expect(driveModel.allTitles[0].memberFilms.count == 1)
        #expect(driveModel.allTitles[0].isFinished && !driveModel.allTitles[0].isUnfinished)
        #expect(driveModel.allTitles[0].resumesMemberFilmKey == nil)
    }

    @Test func matchedTitleRuleAndAllSevenFalsePositiveGuards() throws {
        let animeTV = PosterContentFacts(media: .tv, genreIDs: [16, 878])
        let animeMovie = PosterContentFacts(media: .movie, genreIDs: [16, 878])
        let liveMovie = PosterContentFacts(media: .movie, genreIDs: [28, 18])

        let seriesRow = row(
            1, path: "/private/fixture/TV/Star Ring (2006)/S01/Star Ring S01E01.mkv", daysAgo: 5,
            identity: HomeIdentity(
                title: "Star Ring", alternateTitle: "星环战记", year: 2006, season: 1, episode: 1,
                kind: .episode, guess: .anime, seriesKey: "starring|2006",
                matchedTitle: "星环战记", matchedYear: 2006, artworkSource: .online, contentFacts: animeTV
            )
        )
        // Positive Rule B cases (different folder, matched online).
        let filmOrigin = row(
            2, path: "/private/fixture/Movies/origin.mkv", daysAgo: 1, duration: 8100,
            identity: HomeIdentity(
                title: "origin", year: 2017, kind: .movie, guess: .film, seriesKey: "origin",
                userLocked: true, matchedTitle: "星环战记 Ⅰ 起源", matchedYear: 2017,
                artworkSource: .online, contentFacts: animeMovie
            )
        )
        let filmTheatricalPrefix = row(
            3, path: "/private/fixture/Movies/rebirth.mkv", daysAgo: 2, duration: 6720,
            identity: HomeIdentity(
                title: "rebirth", year: 2019, kind: .movie, guess: .film, seriesKey: "rebirth",
                userLocked: true, matchedTitle: "剧场版 星环战记：复活的星环", matchedYear: 2019,
                artworkSource: .online, contentFacts: animeMovie
            )
        )
        // Guard 6: live-action movie with matching prefix rejected for anime series.
        let filmLiveAction = row(
            4, path: "/private/fixture/Movies/live.mkv", daysAgo: 3, duration: 7200,
            identity: HomeIdentity(
                title: "live", year: 2020, kind: .movie, guess: .film, seriesKey: "live",
                userLocked: true, matchedTitle: "星环战记 真人版", matchedYear: 2020,
                artworkSource: .online, contentFacts: liveMovie
            )
        )
        // Guard 5: prequel year (1995 < 2006 - 1) rejected.
        let filmPrequel = row(
            5, path: "/private/fixture/Movies/old.mkv", daysAgo: 4, duration: 6000,
            identity: HomeIdentity(
                title: "old", year: 1995, kind: .movie, guess: .film, seriesKey: "old",
                userLocked: true, matchedTitle: "星环战记 序章", matchedYear: 1995,
                artworkSource: .online, contentFacts: animeMovie
            )
        )
        // Guard 3: unmatched raw filename outside films folder never auto-joins.
        let unmatchedRaw = row(6, path: "/private/fixture/Downloads/【Ⅰ 起源】【01】.mkv", daysAgo: 6, duration: 8100)

        let builder = HomeModelBuilder(fileExists: { _ in true })
        let model = builder.build(rows: [filmOrigin, filmTheatricalPrefix, filmLiveAction, filmPrequel, seriesRow, unmatchedRaw])
        let series = try #require(model.title(forKey: "starring|2006"))
        #expect(Set(series.memberFilms.map(\.title.key)) == ["origin", "rebirth"])
        #expect(model.title(forKey: "live") != nil, "Guard 6 keeps live-action separate from anime")
        #expect(model.title(forKey: "old") != nil, "Guard 5 keeps prequel separate")
        #expect(model.allTitles.count == 4, "series + live + old + unmatchedRaw")

        // Guard 4 (short title) and no-boundary compound ("夜班" vs "夜班惊魂") and exact-name collision ("Sandglass").
        let shortSeries = row(10, path: "/private/fixture/TV/星 S01E01.mkv", daysAgo: 1)
        let shortFilm = row(
            11, path: "/private/fixture/Movies/a.mkv", daysAgo: 2,
            identity: HomeIdentity(title: "a", kind: .movie, seriesKey: "a", userLocked: true, matchedTitle: "星 海旅人", artworkSource: .online)
        )
        let compoundSeries = row(12, path: "/private/fixture/TV/夜班 S01E01.mkv", daysAgo: 3)
        let compoundFilm = row(
            13, path: "/private/fixture/Movies/b.mkv", daysAgo: 4,
            identity: HomeIdentity(title: "b", kind: .movie, seriesKey: "b", userLocked: true, matchedTitle: "夜班惊魂", artworkSource: .online)
        )
        let exactSeries = row(14, path: "/private/fixture/TV/Sandglass S01E01.mkv", daysAgo: 5)
        let exactFilm = row(
            15, path: "/private/fixture/Movies/Sandglass.mkv", daysAgo: 6,
            identity: HomeIdentity(title: "Sandglass", kind: .movie, seriesKey: "sandglass", userLocked: true, matchedTitle: "Sandglass", artworkSource: .online)
        )
        let guardModel = builder.build(rows: [shortSeries, shortFilm, compoundSeries, compoundFilm, exactSeries, exactFilm])
        #expect(guardModel.allTitles.count == 6, "short title, no-boundary compound, and exact-name collision all stay standalone")

        // Guard 7: two Home series with the same title -> ambiguous -> film stays standalone.
        let dup1 = row(20, path: "/private/fixture/TV/晴空物语 (2015) S01E01.mkv", daysAgo: 1)
        let dup2 = row(21, path: "/private/fixture/TV/晴空物语 (2020) S01E01.mkv", daysAgo: 2)
        let ambFilm = row(
            22, path: "/private/fixture/Movies/sky.mkv", daysAgo: 3,
            identity: HomeIdentity(title: "sky", year: 2022, kind: .movie, seriesKey: "sky", userLocked: true, matchedTitle: "晴空物语 剧场版", matchedYear: 2022, artworkSource: .online)
        )
        let ambModel = builder.build(rows: [dup1, dup2, ambFilm])
        #expect(ambModel.allTitles.count == 3 && ambModel.title(forKey: "sky") != nil)
    }

    @Test func manualPlacementPrecedenceBeatsAutomaticRulesAndHandlesOrphanPins() throws {
        let epPath = "/private/fixture/动漫/（2006）星环战记/S01/【S01】【01】.mkv"
        let folderFilmPath = "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv"
        let spinoffPath = "/private/fixture/Movies/卢修斯外传 (2018).mkv"
        let builder = HomeModelBuilder(fileExists: { _ in true })

        // 1. Manual .standalone blocks Folder rule + Matched-title rule; manual .film attaches non-matching spin-off.
        let excludedPlacement = MediaPlacementRecord(path: folderFilmPath, role: .standalone)
        let pinnedPlacement = MediaPlacementRecord(path: spinoffPath, role: .film, seriesKey: "星环战记")
        let model = builder.build(rows: [
            row(1, path: folderFilmPath, daysAgo: 1, duration: 8100, placement: excludedPlacement),
            row(2, path: spinoffPath, daysAgo: 2, duration: 6000, placement: pinnedPlacement),
            row(3, path: epPath, daysAgo: 3, duration: 1440),
        ])
        #expect(model.allTitles.count == 2)
        let series = try #require(model.allTitles.first { $0.kind == .series })
        #expect(series.key == "星环战记|2006")
        #expect(series.memberFilms.count == 1 && series.memberFilms[0].isManual && series.memberFilms[0].title.displayTitle == "卢修斯外传",
                "base-key alias resolves manual pin to dated series")
        #expect(model.allTitles.contains { $0.kind == .film && $0.items.first?.id == 1 },
                "manual standalone keeps films-folder item standalone")

        // 2. Orphan pin when target series is absent from Recent falls back to standalone (never hides the film).
        let orphanModel = builder.build(rows: [row(2, path: spinoffPath, daysAgo: 1, duration: 6000, placement: pinnedPlacement)])
        #expect(orphanModel.allTitles.count == 1 && orphanModel.allTitles[0].displayTitle == "卢修斯外传")
    }

    @MainActor
    @Test func tilePlayOfResumableMemberFilmDoesNotWidenIntoEpisodeQueue() async throws {
        let rig = try HomeLibraryRig(label: "member-film-no-widen")
        defer { rig.finish() }
        let preferences = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"))
        var opened: [FlayerOpenRequest] = []
        var widenedCount = 0
        let home = FlayerHomeService(
            library: rig.library,
            preferences: preferences,
            online: nil,
            builder: HomeModelBuilder(fileExists: { _ in true }),
            opener: { opened.append($0) },
            queueWidener: { _, _, _, _ in widenedCount += 1 }
        )
        defer { home.model.reader.close() }

        let filmItem = HomeItem(
            id: 2,
            url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv"),
            title: "星环战记 Ⅰ 起源",
            season: nil,
            episode: nil,
            duration: 8100,
            resumePosition: 3200,
            watched: false,
            lastPlayed: Self.epoch
        )
        let epItem = HomeItem(
            id: 1,
            url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【01】.mkv"),
            title: "【S01】【01】",
            season: 1,
            episode: 1,
            duration: 1440,
            resumePosition: 0,
            watched: true,
            lastPlayed: Self.epoch.addingTimeInterval(-86_400)
        )
        let filmTitle = HomeTitle(
            key: "untitled-film1", memberKeys: ["untitled-film1"], displayTitle: "星环战记 Ⅰ 起源",
            kind: .film, guess: .anime, year: 2017, items: [filmItem], resumeItem: filmItem,
            lastPlayed: filmItem.lastPlayed, progress: 3200 / 8100, isFinished: false, isUnfinished: true,
            remainingSeconds: 4900, caption: .year(2017), canReveal: true
        )
        let seriesTitle = HomeTitle(
            key: "星环战记|2006", memberKeys: ["星环战记|2006"], displayTitle: "星环战记",
            kind: .series, guess: .anime, year: 2006, items: [epItem], resumeItem: filmItem,
            lastPlayed: filmItem.lastPlayed, progress: 3200 / 8100, isFinished: false, isUnfinished: true,
            remainingSeconds: 4900, caption: .seriesFilm(title: "星环战记 Ⅰ 起源"), canReveal: true,
            memberFilms: [HomeMemberFilm(title: filmTitle, isManual: false)],
            resumesMemberFilmKey: filmTitle.key
        )

        home.play(seriesTitle)
        await home.queueWideningTask?.value
        #expect(opened.count == 1)
        if case .url(let openedURL) = opened[0].source {
            #expect(openedURL == filmItem.url)
        } else {
            Issue.record("expected .url open source")
        }
        #expect(opened[0].startTime == 3200)
        #expect(widenedCount == 0, "resuming a member film must play alone without widening into episodes")
    }

    @Test func manualEpisodeAndSpecialPlacementsJoinSeriesWithoutIdentityAndDoNotRenameTitle() throws {
        let epPath = "/private/fixture/动漫/（2006）星环战记/S01/【S01】【01】.mkv"
        let movedEpPath = "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅱ 叛途】【02】.mkv"
        let movedSpPath = "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅲ 王道】【03】.mkv"
        let movedWithIdPath = "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅳ 复活的星环】.mkv"

        let builder = HomeModelBuilder(fileExists: { _ in true })
        let epIdentity = HomeIdentity(
            title: "星环战记", year: 2006, season: 1, episode: 1, kind: .episode, guess: .anime,
            seriesKey: "星环战记|2006"
        )
        let filmWithIdentity = HomeIdentity(
            title: "复活的星环", year: 2019, kind: .movie, guess: .film, seriesKey: "复活的星环|2019"
        )
        // Both identity == nil (normal for folded films) and identity != nil land in series.items,
        // produce zero stray Home tiles, and never overwrite the series title even when newest.
        let rows = [
            row(2, path: movedEpPath, daysAgo: 0.1, duration: 7980, identity: nil,
                placement: MediaPlacementRecord(path: movedEpPath, role: .episode, seriesKey: "星环战记|2006")),
            row(3, path: movedSpPath, daysAgo: 0.2, duration: 8400, identity: nil,
                placement: MediaPlacementRecord(path: movedSpPath, role: .special, seriesKey: "星环战记|2006")),
            row(4, path: movedWithIdPath, daysAgo: 0.3, duration: 6720, identity: filmWithIdentity,
                placement: MediaPlacementRecord(path: movedWithIdPath, role: .special, seriesKey: "星环战记|2006")),
            row(1, path: epPath, daysAgo: 2, duration: 1440, identity: epIdentity),
        ]
        let model = builder.build(rows: rows)
        #expect(model.allTitles.count == 1, "manually placed .episode/.special files must never form stray Home tiles")
        let series = try #require(model.allTitles.first)
        #expect(series.kind == .series)
        #expect(series.key == "星环战记|2006")
        #expect(series.displayTitle == "星环战记", "newest manually placed file must not rename the series tile")
        #expect(Set(series.items.map(\.id)) == [1, 2, 3, 4])
        #expect(series.memberFilms.isEmpty)
    }

    @Test func bareSeasonFolderInGenericRootDoesNotFoldSiblingMoviesFolder() throws {
        // Generic container folder (`Downloads`) does NOT match the series name ("晴空物语"), so
        // `Downloads/Season 1/晴空物语 - 01.mkv` must not claim `Downloads/Movies/其他电影.mkv` by Rule A.
        let epPath = "/private/fixture/Downloads/Season 1/晴空物语 - 01.mkv"
        let otherMoviePath = "/private/fixture/Downloads/Movies/漫游太空.mkv"
        let builder = HomeModelBuilder(fileExists: { _ in true })
        let model = builder.build(rows: [
            row(1, path: epPath, daysAgo: 1, duration: 1440),
            row(2, path: otherMoviePath, daysAgo: 2, duration: 6600),
        ])
        #expect(model.allTitles.count == 2, "unrelated Movies folder under generic Downloads must stay separate")
        let series = try #require(model.allTitles.first { $0.kind == .series })
        #expect(series.memberFilms.isEmpty)

        // Contrast: dated series root (`（2006）星环战记`) matches the series base key (year stripped), so it DOES fold.
        let validEp = "/private/fixture/动漫/（2006）星环战记/S01/【S01】【01】.mkv"
        let validFilm = "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv"
        let validModel = builder.build(rows: [
            row(10, path: validEp, daysAgo: 1, duration: 1440),
            row(11, path: validFilm, daysAgo: 2, duration: 8100),
        ])
        #expect(validModel.allTitles.count == 1)
        #expect(validModel.allTitles[0].memberFilms.count == 1)
    }

    @MainActor
    @Test func legacyHandMatchedFilmWithoutMatchedTitleUsesParsedFallbackOnHomeAndDetail() async throws {
        let rig = try HomeLibraryRig(label: "legacy-hand-match")
        defer { rig.finish() }
        let seriesRoot = rig.root.appendingPathComponent("（2006）星环战记", isDirectory: true)
        let s01 = seriesRoot.appendingPathComponent("S01", isDirectory: true)
        let filmsDir = seriesRoot.appendingPathComponent("剧场版合集", isDirectory: true)
        try FileManager.default.createDirectory(at: s01, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: filmsDir, withIntermediateDirectories: true)

        let (epID, _) = try rig.insert("【S01】【01】.mkv", daysAgo: 2, duration: 1440, watched: true, folder: s01.path)
        let (filmID, filmURL) = try rig.insert("【Ⅰ 起源】【01】.mkv", daysAgo: 1, duration: 8100, position: 2400, folder: filmsDir.path)

        let store = try #require(rig.library.artworkStore)
        // Write a legacy artwork row (user_locked = 1, provider = tmdb, provider_id = 9001, matched_title = NULL).
        var epParsed = ParsedMediaTitle()
        epParsed.title = "星环战记"; epParsed.year = 2006; epParsed.season = 1; epParsed.episode = 1; epParsed.kind = .episode
        try store.saveIdentity(MediaIdentityRecord(mediaID: epID, parsed: epParsed))

        let reader = HomeLibraryReader(databaseURL: rig.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true })
        // Determine the film's untitled key first, then write a legacy lock with matchedTitle == nil.
        let initialFilmRow = try #require(reader.rows().first { $0.mediaID == filmID })
        let soloFilmTitle = try #require(builder.build(rows: [initialFilmRow]).allTitles.first)
        try store.lockMatch(
            key: soloFilmTitle.key,
            provider: "tmdb",
            providerID: "9001",
            contentFacts: PosterContentFacts(media: .movie, genreIDs: [16]),
            matchedTitle: nil,
            matchedYear: nil
        )

        let model = builder.build(rows: reader.rows())
        let series = try #require(model.allTitles.first { $0.kind == .series })
        #expect(series.memberFilms.count == 1)
        #expect(series.memberFilms[0].matchedTitle == nil)
        // Home caption uses parsed fallback, never raw stem `【Ⅰ 起源】【01】`.
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(!series.captionText.contains("【"))
            #expect(series.captionText.contains("Ⅰ") && series.captionText.contains("起源"))
        }

        // TitleDetailLocalReader preserves lockedTMDBMovieID and leaves matchedTitle nil so TitleDetail uses parsed fallback.
        let detailReader = TitleDetailLocalReader(databaseURL: rig.library.databaseURL, fileExists: { _ in true })
        let local = detailReader.read(title: series, posterFile: nil)
        let detailFilm = try #require(local.films.first { $0.file.url == filmURL })
        #expect(detailFilm.lockedTMDBMovieID == "9001")
        #expect(detailFilm.isUserLocked == true)
        #expect(detailFilm.matchedTitle == nil)
        #expect(detailFilm.descriptor.fallbackTitle(prefix: "剧场版") == "剧场版 Ⅰ · 起源")
    }

    @Test func homeRoutePlayForSecondClickIncludesResumableMemberFilmURLInOrigin() throws {
        let epURL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/S01/E01.mkv")
        let filmURL = URL(fileURLWithPath: "/private/fixture/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv")
        let epItem = HomeItem(id: 1, url: epURL, title: "E01", season: 1, episode: 1, duration: 1440, resumePosition: 0, watched: true, lastPlayed: Self.epoch.addingTimeInterval(-86_400))
        let filmItem = HomeItem(id: 2, url: filmURL, title: "星环战记 Ⅰ 起源", season: nil, episode: nil, duration: 8100, resumePosition: 2000, watched: false, lastPlayed: Self.epoch)
        let filmTitle = HomeTitle(
            key: "untitled-f1", memberKeys: ["untitled-f1"], displayTitle: "星环战记 Ⅰ 起源", kind: .film, guess: .anime, year: 2017,
            items: [filmItem], resumeItem: filmItem, lastPlayed: Self.epoch, progress: 0.25, isFinished: false, isUnfinished: true,
            remainingSeconds: 6100, caption: .year(2017), canReveal: true
        )
        let seriesTitle = HomeTitle(
            key: "星环战记|2006", memberKeys: ["星环战记|2006"], displayTitle: "星环战记", kind: .series, guess: .anime, year: 2006,
            items: [epItem], resumeItem: filmItem, lastPlayed: Self.epoch, progress: 0.25, isFinished: false, isUnfinished: true,
            remainingSeconds: 6100, caption: .seriesFilm(title: "星环战记 Ⅰ 起源"), canReveal: true,
            memberFilms: [HomeMemberFilm(title: filmTitle, isManual: false, matchedTitle: "星环战记 Ⅰ 起源")],
            resumesMemberFilmKey: filmTitle.key
        )

        var nav = HomeNavigation()
        nav.openTitleByClick(seriesTitle)
        let secondClick = nav.playForSecondClick(clickCount: 2)
        let played = try #require(secondClick)
        #expect(played.key == seriesTitle.key)
        // Playing the resumable member film must keep the detail origin intact and return to the series page on close.
        nav.mediaChanged(url: filmURL, hasMedia: true)
        #expect(nav.route.titleKey == seriesTitle.key)
        nav.mediaChanged(url: nil, hasMedia: false)
        #expect(nav.route.titleKey == seriesTitle.key)
    }

    @Test func filmDescriptorParserSkipsLeadingReleaseGroupTagsAndParsesPartNumbers() {
        let d1 = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/[VCB-Studio] 星环战记 Movie 01 [Ma10p_1080p].mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(d1.partNumber == 1)
        #expect(d1.subtitle?.contains("VCB-Studio") != true)

        let d2 = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/Star Ring/Movies/[ReleaseGroup] Star Ring Part 2 [1080p].mkv"),
            seriesTitles: ["Star Ring"]
        )
        #expect(d2.partNumber == 2)
        #expect(d2.subtitle?.contains("ReleaseGroup") != true)

        let d3 = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/[ReleaseGroup][星环战记][剧场版 03][1080p].mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(d3.partNumber == 3)
        #expect(d3.subtitle?.contains("ReleaseGroup") != true)
    }

    @Test func filmDescriptorParserStripsQuotedListOrdinalWithoutCreatingPartNumber() {
        let d1 = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/01 ｜“雾港的回声”.mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(d1.partNumber == nil)
        #expect(d1.subtitle == "雾港的回声")

        let d2 = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/02 |\"灯塔的约定\" 2004 1080p.mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(d2.partNumber == nil)
        #expect(d2.subtitle == "灯塔的约定")
    }

    @Test func filmDescriptorParserQuotedOrdinalSubfoldersTrailingBracketsAndAudioGuard() {
        // 1.3: Non-Movies subfolders do not leak promoted quoted list ordinals into partNumber.
        let sideStory = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记 (2012)/外传/02 ｜“灯塔的约定”.mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(sideStory.partNumber == nil)
        #expect(sideStory.romanLabel == nil)
        #expect(sideStory.subtitle == "灯塔的约定")

        let seasonFolder = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记 (2012)/S01/05 ｜“雾港的回声”.mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(seasonFolder.partNumber == nil)
        #expect(seasonFolder.romanLabel == nil)
        #expect(seasonFolder.subtitle == "雾港的回声")

        // 1.4: Trailing bracketed descriptors after a quoted title are preserved and parsed.
        let trailingNumeric = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/01 ｜“雾港的回声” [02].mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(trailingNumeric.partNumber == 2)
        #expect(trailingNumeric.romanLabel == "Ⅱ")
        #expect(trailingNumeric.subtitle == "雾港的回声")

        let trailingRoman = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/01 ｜“星环战记” [Ⅰ 起源].mkv"),
            seriesTitles: ["星环战记"]
        )
        #expect(trailingRoman.partNumber == 1)
        #expect(trailingRoman.romanLabel == "Ⅰ")
        #expect(trailingRoman.subtitle == nil)

        // 4.1: Audio files stay on the audio path and do not strip the quoted list ordinal.
        let audioFile = SeriesFilmRules.parseFilmDescriptor(
            from: URL(fileURLWithPath: "/private/fixture/星环战记/Movies/01 ｜“雾港的回声”.flac"),
            seriesTitles: ["星环战记"]
        )
        #expect(audioFile.partNumber == 1)
        #expect(audioFile.romanLabel == "Ⅰ")
        #expect(audioFile.subtitle == "｜“雾港的回声”")
    }

    @Test func settingsSearchFindsLibraryPaneForManualPlacementKeywords() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(FlayerSettingsPane.matching("手动归类").contains(.library))
            #expect(FlayerSettingsPane.matching("manual placement").contains(.library))
        }
    }

    @Test func differentScriptSeriesRootFoldsWhenUniqueAndRejectsSharedOrGenericFolders() throws {
        let builder = HomeModelBuilder(fileExists: { _ in true })

        // Positive: Chinese dated series root holds romanized episode files under S01/ and a sibling 剧场版合集/.
        // Another sibling series under the same generic `动漫/` container must not interfere.
        let ep1 = "/private/fixture/动漫/（2006）星环战记/S01/[Group] Hoshi no Wa - 01.mkv"
        let film1 = "/private/fixture/动漫/（2006）星环战记/剧场版合集/【Ⅰ 起源】【01】.mkv"
        let otherSeriesEp = "/private/fixture/动漫/白昼列车/S01/Daytrain - 01.mkv"
        let uniqueModel = builder.build(rows: [
            row(1, path: ep1, daysAgo: 1, duration: 1440),
            row(2, path: film1, daysAgo: 2, duration: 8100),
            row(3, path: otherSeriesEp, daysAgo: 3, duration: 1440),
        ])
        let starSeries = try #require(uniqueModel.allTitles.first { $0.kind == .series && $0.items.contains { $0.id == 1 } })
        #expect(starSeries.memberFilms.count == 1)
        #expect(starSeries.memberFilms[0].title.items.contains { $0.id == 2 })
        #expect(uniqueModel.allTitles.count == 2, "film folded into Hoshi no Wa; only two series tiles remain")

        // Negative 1: non-generic shared folder holding multiple series (one via Season 1/, another via subfolder).
        let sharedModel1 = builder.build(rows: [
            row(10, path: "/private/fixture/MyShelf/Season 1/晴空物语 - 01.mkv", daysAgo: 1, duration: 1440),
            row(11, path: "/private/fixture/MyShelf/白昼列车/S01/E01.mkv", daysAgo: 2, duration: 1440),
            row(12, path: "/private/fixture/MyShelf/Movies/漫游太空.mkv", daysAgo: 3, duration: 6600),
        ])
        #expect(sharedModel1.allTitles.contains { $0.kind == .film && $0.items.contains { $0.id == 12 } })
        #expect(sharedModel1.allTitles.filter { $0.kind == .series }.allSatisfy { $0.memberFilms.isEmpty })

        // Negative 2: non-generic shared folder holding Season 1/ of one series and a direct episode of another.
        let sharedModel2 = builder.build(rows: [
            row(20, path: "/private/fixture/MyShelf/Season 1/晴空物语 - 01.mkv", daysAgo: 1, duration: 1440),
            row(21, path: "/private/fixture/MyShelf/白昼列车 - 01.mkv", daysAgo: 2, duration: 1440),
            row(22, path: "/private/fixture/MyShelf/Movies/漫游太空.mkv", daysAgo: 3, duration: 6600),
        ])
        #expect(sharedModel2.allTitles.contains { $0.kind == .film && $0.items.contains { $0.id == 22 } })
        #expect(sharedModel2.allTitles.filter { $0.kind == .series }.allSatisfy { $0.memberFilms.isEmpty })

        // Negative 3: generic container folder (`动漫/S01/` + `动漫/剧场版/`) is never accepted even if uniquely occupied.
        let genericModel = builder.build(rows: [
            row(30, path: "/private/fixture/动漫/S01/[Group] Hoshi no Wa - 01.mkv", daysAgo: 1, duration: 1440),
            row(31, path: "/private/fixture/动漫/剧场版/漫游太空.mkv", daysAgo: 2, duration: 6600),
        ])
        #expect(genericModel.allTitles.count == 2)
        #expect(genericModel.allTitles.filter { $0.kind == .series }.allSatisfy { $0.memberFilms.isEmpty })
    }
}
