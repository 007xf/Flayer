import Foundation
import Testing
@testable import Flayer

@Suite("Home model: rules")
struct HomeRulesTests {
    @Test func remainingTimeTextFollowsTheTable() {
        let table: [(seconds: Double, zh: String?, en: String?)] = [
            (-5, nil, nil), (0, nil, nil), (.nan, nil, nil), (.infinity, nil, nil),
            (0.5, "剩余不到 1 分钟", "Less than 1 min left"),
            (59, "剩余不到 1 分钟", "Less than 1 min left"),
            (59.9, "剩余不到 1 分钟", "Less than 1 min left"),
            (60, "剩余 1 分钟", "1 min left"),
            (61, "剩余 2 分钟", "2 min left"),
            (720, "剩余 12 分钟", "12 min left"),
            (2_881, "剩余 49 分钟", "49 min left"),
            (3_540, "剩余 59 分钟", "59 min left"),
            (3_541, "剩余 1 小时", "1 h left"),
            (3_600, "剩余 1 小时", "1 h left"),
            (3_601, "剩余 1 小时 1 分钟", "1 h 1 min left"),
            (3_720, "剩余 1 小时 2 分钟", "1 h 2 min left"),
            (7_199, "剩余 2 小时", "2 h left"),
            (9_000, "剩余 2 小时 30 分钟", "2 h 30 min left"),
            (36_000, "剩余 10 小时", "10 h left"),
        ]
        for row in table {
            FlayerL10n.$override.withValue(.zhHans) { #expect(HomeRules.remainingText(seconds: row.seconds) == row.zh, "\(row.seconds) s in Chinese") }
            FlayerL10n.$override.withValue(.en) { #expect(HomeRules.remainingText(seconds: row.seconds) == row.en, "\(row.seconds) s in English") }
        }
    }

    @Test func theWallIsFewWhenItFillsAtMostHalfARow() {
        let table: [(wall: Int, columns: Int, few: Bool)] = [
            (0, 6, true), (1, 6, true), (2, 6, true), (3, 6, true), (4, 6, false), (6, 6, false), (40, 6, false),
            (0, 2, true), (1, 2, true), (2, 2, false), (2, 5, true), (3, 5, false), (1, 1, false), (0, 0, true), (1, 0, false),
        ]
        for row in table { #expect(HomeRules.isFewTitles(wallCount: row.wall, columns: row.columns) == row.few, "\(row.wall) tiles, \(row.columns) columns") }
    }

    @Test func aSavedPositionIsResumableBetweenTheThresholdAndTheEnd() {
        let table: [(position: Double, duration: Double, resumable: Bool)] = [
            (0, 3000, false), (5, 3000, false), (5.01, 3000, true), (1_200, 3000, true),
            (2_991.9, 3000, true), (2_992, 3000, false), (3_000, 3000, false), (3_100, 3000, false),
            (6, 0, true), (4, 0, false), (.nan, 3000, false), (-3, 3000, false),
        ]
        for row in table { #expect(HomeRules.isResumable(position: row.position, duration: row.duration) == row.resumable, "\(row.position) of \(row.duration)") }
    }
}

@Suite("Home model: titles and lists")
struct HomeModelTitleTests {
    typealias F = HomeFixtures

    @Test func aFilmIsOneTitleWithItsYearAndItsProgress() {
        let model = F.model([F.row(1, "Quiet Salt (2020).mkv", daysAgo: 1, duration: 3000, position: 1_200)])
        let title = model.allTitles[0]
        #expect(model.allTitles.count == 1 && title.kind == .film && title.displayTitle == "Quiet Salt" && title.year == 2020)
        #expect(title.isUnfinished && !title.isFinished && abs(title.progress - 0.4) < 1e-9 && title.remainingSeconds == 1_800)
        #expect(title.caption == .year(2020) && title.captionText == "2020")
        FlayerL10n.$override.withValue(.zhHans) { #expect(title.metaLine == "2020 · 剩余 30 分钟") }
        FlayerL10n.$override.withValue(.en) { #expect(title.metaLine == "2020 · 30 min left") }
        #expect(title.resumeStartTime == 1_200 && title.canReveal)
    }

    @Test func aFilmWithoutAYearHasNoCaptionAndAFinishedFilmShowsTheMark() {
        let unknownYear = F.title("Quiet Salt.mkv", position: 100)
        #expect(unknownYear.caption == .none)
        FlayerL10n.$override.withValue(.zhHans) { #expect(unknownYear.metaLine == "剩余 49 分钟") }
        let done = F.title("Quiet Salt (2020).mkv", watched: true)
        #expect(done.isFinished && !done.isUnfinished && done.progress == 1 && done.remainingSeconds == nil && done.resumeStartTime == nil)
        #expect(done.metaLine == "2020")
    }

    @Test func aFilmNeverStartedIsNeitherFinishedNorUnfinished() {
        let started = F.title("Quiet Salt (2020).mkv", position: 3)   // under the threshold: the player starts it from the beginning
        #expect(!started.isFinished && !started.isUnfinished && started.progress == 0 && started.remainingSeconds == nil)
    }

    @Test func theEpisodesOfASeriesAreOneTitleCaptionedByTheEpisodeItWillResume() {
        let model = F.model([
            F.row(1, "Harbour Lights S02E03.mkv", daysAgo: 5, duration: 1_400, watched: true),
            F.row(2, "Harbour Lights S02E04.mkv", daysAgo: 1, duration: 1_400, position: 600),
            F.row(3, "Harbour Lights S02E02.mkv", daysAgo: 9, duration: 1_400, watched: true),
        ])
        #expect(model.allTitles.count == 1)
        let title = model.allTitles[0]
        #expect(title.kind == .series && title.items.map(\.id) == [2, 1, 3] && title.resumeItem.id == 2)
        #expect(title.caption == .episode(season: 2, episode: 4) && title.isUnfinished && abs(title.progress - 600 / 1_400) < 1e-9)
        FlayerL10n.$override.withValue(.zhHans) { #expect(title.captionText == "第 2 季 · 第 4 集" && title.metaLine == "第 2 季 · 第 4 集 · 剩余 14 分钟") }
        FlayerL10n.$override.withValue(.en) { #expect(title.captionText == "Season 2 · Episode 4" && title.metaLine == "Season 2 · Episode 4 · 14 min left") }
    }

    @Test func theResumedEpisodeIsTheMostRecentResumableOne() {
        let model = F.model([
            F.row(1, "Harbour Lights S01E01.mkv", daysAgo: 1, duration: 1_400, watched: true),
            F.row(2, "Harbour Lights S01E02.mkv", daysAgo: 3, duration: 1_400, position: 300),
            F.row(3, "Harbour Lights S01E03.mkv", daysAgo: 8, duration: 1_400, position: 900),
        ])
        let title = model.allTitles[0]
        #expect(title.resumeItem.id == 2 && title.caption == .episode(season: 1, episode: 2) && title.lastPlayed == F.epoch.addingTimeInterval(-86_400))
    }

    @Test func aFinishedSeriesIsCaptionedByHowManyEpisodesWerePlayed() {
        let model = F.model([
            F.row(1, "Harbour Lights S01E01.mkv", daysAgo: 1, duration: 1_400, watched: true),
            F.row(2, "Harbour Lights S01E02.mkv", daysAgo: 2, duration: 1_400, watched: true),
            F.row(3, "Harbour Lights S01E03.mkv", daysAgo: 3, duration: 1_400, watched: true),
        ])
        let title = model.allTitles[0]
        #expect(title.isFinished && !title.isUnfinished && title.progress == 1 && title.resumeItem.id == 1)
        FlayerL10n.$override.withValue(.zhHans) { #expect(title.captionText == "3 集" && title.metaLine == "3 集") }
        FlayerL10n.$override.withValue(.en) { #expect(title.captionText == "3 episodes") }
        let single = F.model([F.row(1, "Harbour Lights S01E01.mkv", daysAgo: 1, duration: 1_400, watched: true)]).allTitles[0]
        FlayerL10n.$override.withValue(.zhHans) { #expect(single.captionText == "1 集") }
        FlayerL10n.$override.withValue(.en) { #expect(single.captionText == "1 episode") }
    }

    @Test func partsOfTheCaptionAreLeftOutWhenTheNameDoesNotSayThem() {
        #expect(HomeCaption.episode(season: nil, episode: 7).text.contains("7") && !HomeCaption.episode(season: nil, episode: 7).text.contains("季"))
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(HomeCaption.episode(season: nil, episode: 7).text == "第 7 集")
            #expect(HomeCaption.episode(season: 3, episode: nil).text == "第 3 季")
            #expect(HomeCaption.episode(season: nil, episode: nil).text.isEmpty && HomeCaption.none.text.isEmpty)
        }
        // A series whose files carry no numbers is captioned by the number of files, not by an empty line.
        let identity = HomeIdentity(title: "Harbour Lights", kind: .episode, guess: .series, seriesKey: "harbourlights")
        let bare = F.model([F.row(1, "a.mkv", daysAgo: 1, duration: 1_400, position: 300, identity: identity), F.row(2, "b.mkv", daysAgo: 2, duration: 1_400, watched: true, identity: identity)]).allTitles[0]
        #expect(bare.kind == .series && bare.isUnfinished && bare.caption == .episodeCount(2))
    }

    @Test func keysThatDifferOnlyByAYearAreMergedForASeries() {
        let model = F.model([
            F.row(1, "Harbour Lights (2018) S01E01.mkv", daysAgo: 4, duration: 1_400, watched: true),
            F.row(2, "Harbour Lights S01E02.mkv", daysAgo: 1, duration: 1_400, position: 500),
        ])
        #expect(model.allTitles.count == 1)
        let title = model.allTitles[0]
        #expect(title.key == "harbourlights|2018" && Set(title.memberKeys) == ["harbourlights|2018", "harbourlights"] && title.items.count == 2)
        #expect(title.resumeItem.id == 2 && title.lastPlayed == F.epoch.addingTimeInterval(-86_400))
    }

    @Test func twoDifferentYearsOrAFilmAreNeverMerged() {
        let two = F.model([
            F.row(1, "Harbour Lights (2018) S01E01.mkv", daysAgo: 1, duration: 1_400, position: 300),
            F.row(2, "Harbour Lights (2019) S01E01.mkv", daysAgo: 2, duration: 1_400, position: 300),
            F.row(3, "Harbour Lights S01E05.mkv", daysAgo: 3, duration: 1_400, position: 300),
        ])
        #expect(two.allTitles.count == 3)
        let film = F.model([
            F.row(1, "Quiet Salt (2020).mkv", daysAgo: 1, position: 300),
            F.row(2, "Quiet Salt.mkv", daysAgo: 2, position: 300),
        ])
        #expect(film.allTitles.count == 2)
        let mixed = F.model([
            F.row(1, "Harbour Lights (2018).mkv", daysAgo: 1, position: 300),
            F.row(2, "Harbour Lights S01E02.mkv", daysAgo: 2, duration: 1_400, position: 300),
        ])
        #expect(mixed.allTitles.count == 2, "a film does not absorb the episodes of a show of the same name")
    }

    /// A film and a series that share a cleaned title are two tiles (they used to merge into one series tile), with different keys so
    /// that each has its own poster; without a series of that name the film keeps its plain key.
    @Test func aFilmAndASeriesOfTheSameNameAreTwoTitles() {
        let model = F.model([
            F.row(1, "Dune.mkv", daysAgo: 1, position: 300),
            F.row(2, "Dune.S01E01.mkv", daysAgo: 2, duration: 1_400, position: 300),
        ])
        #expect(model.allTitles.count == 2)
        let film = model.allTitles.first { $0.kind == .film }
        let series = model.allTitles.first { $0.kind == .series }
        #expect(film != nil && series != nil && film?.key != series?.key && film?.items.count == 1 && series?.items.count == 1)
        #expect(series?.key == "dune", "the series keeps the key it always had")
        let dated = F.model([
            F.row(1, "Dune (2021).mkv", daysAgo: 1, position: 300),
            F.row(2, "Dune (2021) S01E01.mkv", daysAgo: 2, duration: 1_400, position: 300),
            F.row(3, "Dune (2021) S01E02.mkv", daysAgo: 3, duration: 1_400, position: 300),
        ])
        #expect(dated.allTitles.count == 2 && Set(dated.allTitles.map(\.key)).count == 2)
        #expect(dated.allTitles.first { $0.kind == .series }?.items.count == 2)
        let alone = F.model([F.row(1, "Dune.mkv", daysAgo: 1, position: 300)])
        #expect(alone.allTitles.first?.key == "dune", "a film with no series of its name keeps its plain key (and its stored poster)")
    }

    @Test func theNumberBesideTheWallIsTheNumberOfTilesUnderIt() {
        let model = F.model([
            F.row(1, "Night Shift S02E05.mkv", daysAgo: 1, duration: 1_400, position: 700),
            F.row(2, "Paper Kite (2016).mkv", daysAgo: 2, watched: true),
            F.row(3, "Fog Harbour (2019).mkv", daysAgo: 3, watched: true),
            F.row(4, "Night Harbor (2022).mkv", daysAgo: 4, watched: true),
        ])
        #expect(model.allTitles.count == 4 && model.hero != nil && model.wall.count == 3)
        #expect(HomeWallSection.countText(shown: model.wall.count) == FL("3 部"), "the home page counts its tiles, not the hero's title")
        #expect(HomeWallSection.countText(shown: model.allTitles.count) == FL("4 部"), "the 最近播放 page shows every title")
    }

    @Test func storedIdentificationDecidesTheKeyAndTheSeasonAndEpisode() {
        let identity = HomeIdentity(title: "Night Shift", year: 2015, season: 4, episode: 9, kind: .episode, guess: .series, seriesKey: "nightshift|2015")
        let model = F.model([F.row(1, "whatever.mkv", daysAgo: 1, duration: 1_400, position: 700, identity: identity)])
        let title = model.allTitles[0]
        #expect(title.key == "nightshift|2015" && title.displayTitle == "Night Shift" && title.kind == .series && title.guess == .series)
        #expect(title.caption == .episode(season: 4, episode: 9))
    }

    @Test func theThreeListsFollowTheRules() {
        let rows = [
            F.row(1, "Quiet Salt (2020).mkv", daysAgo: 1, position: 1_000),            // unfinished, newest: hero
            F.row(2, "Paper Lanterns (2019).mkv", daysAgo: 2, watched: true),           // finished
            F.row(3, "Harbour Lights S01E02.mkv", daysAgo: 3, duration: 1_400, position: 400),
            F.row(4, "Deep Orchard (2017).mkv", daysAgo: 4, position: 2_000),
            F.row(5, "Slow Harvest (2016).mkv", daysAgo: 5, position: 1_500),
            F.row(6, "Copper Rain (2014).mkv", daysAgo: 6, position: 600),
            F.row(7, "Glass Fields (2013).mkv", daysAgo: 7, watched: true),
        ]
        let model = F.model(rows)
        #expect(model.hero?.displayTitle == "Quiet Salt")
        #expect(model.continueWatching.map(\.displayTitle) == ["Harbour Lights", "Deep Orchard", "Slow Harvest", "Copper Rain"], "other unfinished titles, most recent first, five at most (the widest strip shows five)")
        #expect(model.wall.count == 6 && !model.wall.contains { $0.key == model.hero?.key } && model.wall.first?.displayTitle == "Paper Lanterns")
        #expect(model.allTitles.count == 7 && model.allTitles.first?.key == model.hero?.key)
        #expect(zip(model.allTitles, model.allTitles.dropFirst()).allSatisfy { $0.lastPlayed >= $1.lastPlayed })
        #expect(model.wall.contains { $0.displayTitle == "Copper Rain" } && !model.isEmpty)
    }

    @Test func withNothingUnfinishedThereIsNoHeroAndTheWallHoldsEverything() {
        let model = F.model([F.row(1, "Quiet Salt (2020).mkv", daysAgo: 1, watched: true), F.row(2, "Paper Lanterns (2019).mkv", daysAgo: 2, watched: true)])
        #expect(model.hero == nil && model.continueWatching.isEmpty && model.wall.count == 2)
        #expect(HomeModel.empty.isEmpty && HomeModel.empty.hero == nil)
    }

    @Test func onlyFilesThatExistAndVideosAndDriveFilesAreTitles() {
        let rows = [
            F.row(1, "Quiet Salt (2020).mkv", daysAgo: 1, position: 300),
            F.row(2, "Gone Film (2012).mkv", daysAgo: 2, position: 300),
            F.row(3, "Evening Song.flac", daysAgo: 3),
            HomeMediaRow(mediaID: 4, url: URL(string: "https://live.example.org/room/1")!, lastPlayed: F.epoch.addingTimeInterval(-4 * 86_400)),
            HomeMediaRow(mediaID: 5, url: URL(string: "drive://shelf/Drive%20Film%20(2011).mkv")!, libraryTitle: "Drive Film (2011)", duration: 3000,
                         lastPlayed: F.epoch.addingTimeInterval(-5 * 86_400), resumePosition: 900),
        ]
        let builder = HomeModelBuilder(fileExists: { $0.lastPathComponent != "Gone Film (2012).mkv" }, acceptsRemote: { $0.scheme == "drive" })
        let model = builder.build(rows: rows)
        #expect(model.allTitles.map(\.displayTitle) == ["Quiet Salt", "Drive Film"])
        #expect(model.allTitles[1].canReveal == false && model.allTitles[0].canReveal == true)
    }

    @Test func theModelIsCappedAtTheMaximumNumberOfTitles() {
        let rows = (1...(HomeModelBuilder.maximumTitles + 30)).map { F.row(Int64($0), "Invented Film \($0 * 7) (20\(10 + $0 % 10)).mkv", daysAgo: Double($0)) }
        let model = F.model(rows)
        #expect(model.allTitles.count == HomeModelBuilder.maximumTitles)
        #expect(model.allTitles.first?.lastPlayed == F.epoch.addingTimeInterval(-86_400))
    }

    @Test func aTitleListsItsFilesForThePosterResolverResumeFileFirst() {
        let title = F.model([
            F.row(1, "Harbour Lights S01E01.mkv", daysAgo: 1, duration: 1_400, watched: true),
            F.row(2, "Harbour Lights S01E02.mkv", daysAgo: 2, duration: 1_400, position: 300),
        ]).allTitles[0]
        #expect(title.artworkItems.map(\.mediaID) == [2, 1] && title.mediaIDs == [1, 2])
    }
}

@MainActor
@Suite("Home model: reading the library", .serialized)
struct HomeModelStoreTests {
    @Test func buildingFiveHundredTitlesIsOneQueryOffTheMainThread() async throws {
        let rig = try HomeLibraryRig(label: "home500")
        defer { rig.finish() }
        let database = try #require(rig.library.database)
        try database.transaction {
            for index in 1...500 {
                let played = HomeFixtures.epoch.addingTimeInterval(-Double(index) * 3_600).timeIntervalSince1970
                try database.run("""
                    INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, duration, resume_position)
                    VALUES (?, ?, 'file', 'mkv', 1, ?, ?, 3000, ?)
                    """, [.text("/Volumes/Shelf/Invented Film \(index * 3) (20\(10 + index % 10)).mkv"), .text("Invented Film \(index)"), .real(played), .real(played), .real(index % 3 == 0 ? 900 : 0)])
            }
        }
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        await store.refreshAndWait()
        #expect(store.reader.queryCount == 1, "one statement reads every row, whatever their number")
        #expect(store.reader.mainThreadQueryCount == 0, "the read runs off the main thread")
        #expect(store.model.allTitles.count == HomeModelBuilder.maximumTitles && store.model.hero != nil && store.hasLoaded)
        await store.refreshAndWait()
        #expect(store.reader.queryCount == 2, "a refresh is one more query")
    }

    @Test func buildingTheModelDoesNotRunOnTheMainActor() async throws {
        let rig = try HomeLibraryRig(label: "homeoff")
        defer { rig.finish() }
        for index in 1...20 { try rig.insert("Invented Film \(index * 11) (2015).mkv", daysAgo: Double(index), position: 600) }
        let observed = MainThreadWitness()
        let builder = HomeModelBuilder(fileExists: { _ in observed.note(); return true }, acceptsRemote: { _ in observed.note(); return false })
        let store = FlayerHomeModelStore(library: rig.library, builder: builder)
        defer { store.reader.close() }
        await store.refreshAndWait()
        #expect(observed.calls > 0 && observed.onMain == 0, "the existence checks of the build ran off the main thread")
        #expect(store.model.allTitles.count == 20)
    }

    @Test func theIdentificationRowsComeWithTheSameRead() async throws {
        let rig = try HomeLibraryRig(label: "homeid")
        defer { rig.finish() }
        let first = try rig.insert("misc-0001.mkv", daysAgo: 1, duration: 1_400, position: 300)
        var parsed = ParsedMediaTitle()
        parsed.title = "Night Shift"; parsed.year = 2015; parsed.season = 3; parsed.episode = 8; parsed.kind = .episode
        try #require(rig.library.artworkStore).saveIdentity(MediaIdentityRecord(mediaID: first.id, parsed: parsed))
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        await store.refreshAndWait()
        let title = try #require(store.model.hero)
        #expect(title.key == "nightshift|2015" && title.displayTitle == "Night Shift" && title.caption == .episode(season: 3, episode: 8))
        #expect(store.reader.queryCount == 1)
    }

    @Test func theModelFollowsChangesOfTheLibrary() async throws {
        let rig = try HomeLibraryRig(label: "homefollow")
        defer { rig.finish() }
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        store.start()
        await store.refreshAndWait()
        #expect(store.model.isEmpty && store.hasLoaded)
        try rig.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        rig.library.refreshAll()
        for _ in 0..<80 where store.model.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(store.model.allTitles.map(\.displayTitle) == ["Quiet Salt"])
    }

    @Test func aBurstOfRefreshRequestsIsFoldedIntoOneMoreBuild() async throws {
        let rig = try HomeLibraryRig(label: "homeburst")
        defer { rig.finish() }
        try rig.insert("Quiet Salt (2020).mkv", daysAgo: 1, position: 600)
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        for _ in 0..<10 { store.refresh() }
        await store.refreshAndWait()
        #expect(store.builds <= 2 && store.model.allTitles.count == 1)
    }
}

private final class MainThreadWitness: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0, main = 0
    func note() { lock.lock(); total += 1; if Thread.isMainThread { main += 1 }; lock.unlock() }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return total }
    var onMain: Int { lock.lock(); defer { lock.unlock() }; return main }
}
