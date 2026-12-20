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

    @Test func remoteTitleLookupDoesNotTreatTheServerPathAsAMacHomeDirectory() throws {
        var row = F.row(1, "07.mkv", daysAgo: 1)
        let server = try #require(URL(string: "https://catalog.invalid"))
        row.url = ["Users", "Night Shift (2015)", "Season 02", "07.mkv"].reduce(server) { $0.appendingPathComponent($1) }
        let home = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { $0.host == "catalog.invalid" })
        let title = try #require(home.build(rows: [row]).allTitles.first)
        #expect(title.displayTitle == "Night Shift")
        #expect(title.year == 2015 && title.kind == .series)
        #expect(title.resumeItem.season == 2 && title.resumeItem.episode == 7)
    }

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
        let identity = HomeIdentity(title: "Harbour Lights", kind: .episode, guess: .series, seriesKey: "harbourlights", source: .nfo)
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
        let identity = HomeIdentity(title: "Night Shift", year: 2015, season: 4, episode: 9, kind: .episode, guess: .series, seriesKey: "nightshift|2015", source: .nfo)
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

    @Test func fullyBracketedEpisodesDirectlyUnderYearPrefixedSeriesFolderShareOneHomeTitle() throws {
        let folder = "动漫/（2007）晴空物语"
        let ep1Name = "【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv"
        let ep2Name = "【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】.mkv"

        // Local paths
        let localModel = F.model([
            F.row(1, ep1Name, daysAgo: 2, duration: 1_400, watched: true, folder: "/Volumes/Shelf/" + folder),
            F.row(2, ep2Name, daysAgo: 1, duration: 1_400, position: 500, folder: "/Volumes/Shelf/" + folder),
        ])
        #expect(localModel.allTitles.count == 1)
        let localTitle = try #require(localModel.allTitles.first)
        #expect(localTitle.key == "晴空物语|2007")
        #expect(localTitle.displayTitle == "晴空物语" && localTitle.year == 2007 && localTitle.kind == .series)
        #expect(localTitle.items.map(\.episode) == [2, 1])

        // Remote drive URLs (percent-encoded HTTP URL)
        func remoteURL(_ relPath: String) throws -> URL {
            var components = URLComponents()
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = 18686
            components.path = "/" + relPath
            return try #require(components.url)
        }
        let remote1 = try remoteURL(folder + "/" + ep1Name)
        let remote2 = try remoteURL(folder + "/" + ep2Name)
        let remoteBuilder = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { $0.host == "127.0.0.1" })
        let remoteModel = remoteBuilder.build(rows: [
            HomeMediaRow(mediaID: 12, url: remote2, libraryTitle: (ep2Name as NSString).deletingPathExtension, duration: 1_400,
                         lastPlayed: F.epoch.addingTimeInterval(-86_400), resumePosition: 500),
            HomeMediaRow(mediaID: 11, url: remote1, libraryTitle: (ep1Name as NSString).deletingPathExtension, duration: 1_400,
                         lastPlayed: F.epoch.addingTimeInterval(-2 * 86_400), watched: true),
        ])
        #expect(remoteModel.allTitles.count == 1)
        let remoteTitle = try #require(remoteModel.allTitles.first)
        #expect(remoteTitle.key == "晴空物语|2007")
        #expect(remoteTitle.displayTitle == "晴空物语" && remoteTitle.year == 2007 && remoteTitle.kind == .series)
        #expect(remoteTitle.items.map(\.episode) == [2, 1])
    }

    @Test func seasonZeroHomeCaptionsNeverShowSeasonZeroAndIncludeSpecialDetails() throws {
        // Direct HomeCaption checks across zh-Hans and en.
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(HomeCaption.episode(season: 0, episode: nil).text == "特别篇")
            #expect(HomeCaption.episode(season: 0, episode: 3).text == "特别篇 · 第 3 集")
            #expect(!HomeCaption.episode(season: 0, episode: nil).text.contains("0"))
            #expect(!HomeCaption.episode(season: 0, episode: 3).text.contains("第 0 季"))
            #expect(HomeCaption.special(fractionalEpisode: "8.5").text == "特别篇 · 第 8.5 集")
            #expect(HomeCaption.special(detail: "星之梦境").text == "特别篇 · 星之梦境")
            #expect(HomeCaption.special(detail: "OVA").text == "特别篇 · OVA")
            #expect(HomeCaption.special(detail: "特别篇").text == "特别篇")
            #expect(HomeCaption.special().text == "特别篇")
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(HomeCaption.episode(season: 0, episode: nil).text == "Specials")
            #expect(HomeCaption.episode(season: 0, episode: 3).text == "Specials · Episode 3")
            #expect(HomeCaption.episode(season: 0, episode: 3).compactText == "Specials · Episode 3")
            #expect(HomeCaption.special(fractionalEpisode: "8.5").text == "Specials · Episode 8.5")
            #expect(HomeCaption.special(detail: "星之梦境").text == "Specials · 星之梦境")
            #expect(HomeCaption.special(detail: "OVA").text == "Specials · OVA")
            #expect(HomeCaption.special(detail: "特别篇").text == "Specials")
            #expect(HomeCaption.special().text == "Specials")
        }

        // End-to-end HomeModelBuilder captions for resumed season-0 items.
        let s01 = "/private/fixture/动漫/（2006）星环战记/S01"
        let recapTitle = try #require(F.model([
            F.row(1, "【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 1, duration: 1_440, position: 600, folder: s01),
            F.row(2, "【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 2, duration: 1_440, watched: true, folder: s01),
        ]).allTitles.first)
        FlayerL10n.$override.withValue(.zhHans) { #expect(recapTitle.captionText == "特别篇 · 第 8.5 集") }
        FlayerL10n.$override.withValue(.en) { #expect(recapTitle.captionText == "Specials · Episode 8.5") }

        let titledOVATitle = try #require(F.model([
            F.row(1, "【S01】【OVA】【星之梦境】【HEVC 3840×2160P FLAC】星之梦境.mkv", daysAgo: 1, duration: 1_440, position: 600, folder: s01),
            F.row(2, "【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 2, duration: 1_440, watched: true, folder: s01),
        ]).allTitles.first)
        FlayerL10n.$override.withValue(.zhHans) { #expect(titledOVATitle.captionText == "特别篇 · 星之梦境") }
        FlayerL10n.$override.withValue(.en) { #expect(titledOVATitle.captionText == "Specials · 星之梦境") }

        let unnamedOVATitle = try #require(F.model([
            F.row(1, "【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 1, duration: 1_440, position: 600, folder: s01),
            F.row(2, "【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 2, duration: 1_440, watched: true, folder: s01),
        ]).allTitles.first)
        FlayerL10n.$override.withValue(.zhHans) { #expect(unnamedOVATitle.captionText == "特别篇 · OVA") }
        FlayerL10n.$override.withValue(.en) { #expect(unnamedOVATitle.captionText == "Specials · OVA") }

        let numberedSpecial = try #require(F.model([
            F.row(1, "Night Shift S00E03 Making Of.mkv", daysAgo: 1, duration: 1_440, position: 600),
        ]).allTitles.first)
        FlayerL10n.$override.withValue(.zhHans) { #expect(numberedSpecial.captionText == "特别篇 · 第 3 集") }
        FlayerL10n.$override.withValue(.en) { #expect(numberedSpecial.captionText == "Specials · Episode 3") }

        let plainSpecialIdentity = HomeIdentity(title: "Night Shift", season: 0, episode: nil, kind: .special, guess: .series, seriesKey: "nightshift", source: .nfo)
        let plainSpecial = try #require(F.model([
            F.row(1, "a1b2c3d4e5f6.mkv", daysAgo: 1, duration: 1_440, position: 600, identity: plainSpecialIdentity),
        ]).allTitles.first)
        FlayerL10n.$override.withValue(.zhHans) { #expect(plainSpecial.captionText == "特别篇") }
        FlayerL10n.$override.withValue(.en) { #expect(plainSpecial.captionText == "Specials") }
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
        try #require(rig.library.artworkStore).saveIdentity(MediaIdentityRecord(mediaID: first.id, parsed: parsed, source: .nfo))
        let store = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { store.reader.close() }
        await store.refreshAndWait()
        let title = try #require(store.model.hero)
        #expect(title.key == "nightshift|2015" && title.displayTitle == "Night Shift" && title.caption == .episode(season: 3, episode: 8))
        #expect(store.reader.queryCount == 1)
    }

    @Test func stalePerEpisodeKeysHealAndPosterPipelineWritesSeriesKey() async throws {
        let rig = try HomeLibraryRig(label: "heal-shape-a")
        defer { rig.finish() }
        let database = try #require(rig.library.database)
        let artworkStore = try #require(rig.library.artworkStore)
        func remoteURL(_ relPath: String) throws -> URL {
            var components = URLComponents()
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = 18686
            components.path = "/" + relPath
            return try #require(components.url)
        }
        let ep1URL = try remoteURL("动漫/（2007）晴空物语/【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv")
        let ep2URL = try remoteURL("动漫/（2007）晴空物语/【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】.mkv")
        let t1 = HomeFixtures.epoch.addingTimeInterval(-2 * 86_400).timeIntervalSince1970
        let t2 = HomeFixtures.epoch.addingTimeInterval(-86_400).timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, duration, resume_position, watched)
            VALUES (?, '【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】', 'url', 'mkv', 1, ?, ?, 1440, 0, 1)
            """, [.text(ep1URL.absoluteString), .real(t1), .real(t1)])
        let id1 = database.lastInsertRowID
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, duration, resume_position, watched)
            VALUES (?, '【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】', 'url', 'mkv', 1, ?, ?, 1440, 500, 0)
            """, [.text(ep2URL.absoluteString), .real(t2), .real(t2)])
        let id2 = database.lastInsertRowID

        // Seed stale per-episode keys (source = 'name', right parsed fields, wrong series_key).
        var p1 = ParsedMediaTitle(); p1.title = "晴空物语"; p1.year = 2007; p1.season = 1; p1.episode = 1; p1.kind = .episode
        var r1 = MediaIdentityRecord(mediaID: id1, parsed: p1, source: .name)
        r1.seriesKey = "起跑的少女"
        try artworkStore.saveIdentity(r1)
        var p2 = ParsedMediaTitle(); p2.title = "晴空物语"; p2.year = 2007; p2.season = 1; p2.episode = 2; p2.kind = .episode
        var r2 = MediaIdentityRecord(mediaID: id2, parsed: p2, source: .name)
        r2.seriesKey = "努力的结果"
        try artworkStore.saveIdentity(r2)

        let builder = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { $0.host == "127.0.0.1" })
        let homeStore = FlayerHomeModelStore(library: rig.library, builder: builder)
        defer { homeStore.reader.close() }
        await homeStore.refreshAndWait()
        #expect(homeStore.model.allTitles.count == 1)
        let title = try #require(homeStore.model.allTitles.first)
        #expect(title.key == "晴空物语|2007" && title.items.count == 2)

        // Running the poster pipeline (even if given a stale key) stores the real series key, never the stale key.
        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))
        _ = await resolver.resolve(seriesKey: "起跑的少女", items: [ArtworkItem(mediaID: id1, url: ep1URL)], onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: id1)?.seriesKey == "晴空物语|2007")
        _ = await resolver.resolve(seriesKey: title.key, items: title.artworkItems, onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: id1)?.seriesKey == "晴空物语|2007")
        #expect(artworkStore.identity(mediaID: id2)?.seriesKey == "晴空物语|2007")
    }

    @Test func networkKeyIsNotPersistedAndIsIgnoredOnceURLIsOwned() async throws {
        let rig = try HomeLibraryRig(label: "network-key-heal")
        defer { rig.finish() }
        let database = try #require(rig.library.database)
        let artworkStore = try #require(rig.library.artworkStore)
        var components = URLComponents()
        components.scheme = "http"; components.host = "127.0.0.1"; components.port = 18686
        components.path = "/动漫/（2007）晴空物语/【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv"
        let remoteURL = try #require(components.url)
        let played = HomeFixtures.epoch.addingTimeInterval(-86_400).timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, duration, resume_position)
            VALUES (?, 'ep1', 'url', 'mkv', 1, ?, ?, 1440, 300)
            """, [.text(remoteURL.absoluteString), .real(played), .real(played)])
        let mediaID = database.lastInsertRowID

        // Poster resolver never writes a network-… key into media_identity.
        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))
        _ = await resolver.resolve(seriesKey: "network-\(mediaID)", items: [ArtworkItem(mediaID: mediaID, url: remoteURL)], onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: mediaID) == nil)

        // Even if an older version persisted a network-… key, Home ignores it once the URL is owned.
        var stale = MediaIdentityRecord(mediaID: mediaID, parsed: ParsedMediaTitle(), source: .name)
        stale.title = "ep1"
        stale.seriesKey = "network-\(mediaID)"
        try artworkStore.saveIdentity(stale)
        let builder = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { $0.host == "127.0.0.1" })
        let homeStore = FlayerHomeModelStore(library: rig.library, builder: builder)
        defer { homeStore.reader.close() }
        await homeStore.refreshAndWait()
        let title = try #require(homeStore.model.allTitles.first)
        #expect(title.key == "晴空物语|2007" && title.displayTitle == "晴空物语")
    }

    @Test func userLockedMatchAndLegitimateKeyOverridesKeepTheirKeys() async throws {
        let rig = try HomeLibraryRig(label: "locked-and-aliases")
        defer { rig.finish() }
        let artworkStore = try #require(rig.library.artworkStore)
        let ep1 = try rig.insert("【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv", daysAgo: 1, duration: 1_440, position: 300,
                                 folder: rig.root.appendingPathComponent("动漫/（2007）晴空物语").path)
        var stale = ParsedMediaTitle(); stale.title = "起跑的少女"; stale.kind = .movie
        var staleRecord = MediaIdentityRecord(mediaID: ep1.id, parsed: stale, source: .name)
        staleRecord.seriesKey = "起跑的少女"
        try artworkStore.saveIdentity(staleRecord)
        try artworkStore.lockMatch(key: "起跑的少女", provider: "tmdb", providerID: "42")

        let homeStore = FlayerHomeModelStore(library: rig.library, builder: HomeFixtures.builder)
        defer { homeStore.reader.close() }
        await homeStore.refreshAndWait()
        let lockedTitle = try #require(homeStore.model.allTitles.first)
        #expect(lockedTitle.key == "起跑的少女", "a user-locked match keeps its key")

        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))
        _ = await resolver.resolve(seriesKey: "起跑的少女", items: [ArtworkItem(mediaID: ep1.id, url: ep1.url)], onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: ep1.id)?.seriesKey == "起跑的少女")

        // Legitimate overrides: year-less series folded into a dated series key, and film collision suffix.
        let seriesEp = try rig.insert("Harbour Lights S01E02.mkv", daysAgo: 2, duration: 1_400, position: 400)
        _ = await resolver.resolve(seriesKey: "harbourlights|2018", items: [ArtworkItem(mediaID: seriesEp.id, url: seriesEp.url)], onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: seriesEp.id)?.seriesKey == "harbourlights|2018")

        let film = try rig.insert("Dune.mkv", daysAgo: 3, duration: 6_000, position: 400)
        _ = await resolver.resolve(seriesKey: "dune#film", items: [ArtworkItem(mediaID: film.id, url: film.url)], onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: film.id)?.seriesKey == "dune#film")
        await homeStore.refreshAndWait()
        #expect(homeStore.model.allTitles.contains { $0.key == "harbourlights|2018" })
        #expect(homeStore.model.allTitles.contains { $0.key == "dune#film" })
    }

    @Test func nfoWithDifferentTitleKeepsLargeSeriesAndFilmUnderTheirHomeKeys() async throws {
        let rig = try HomeLibraryRig(label: "nfo-home-keys")
        defer { rig.finish() }
        let artworkStore = try #require(rig.library.artworkStore)
        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))

        // 1. Local series with 20 episodes (> ArtworkIdentifier.maximumItems == 16) and a tvshow.nfo with a different title.
        let seriesDir = rig.root.appendingPathComponent("Harbor Lights", isDirectory: true)
        try FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)
        try """
            <?xml version="1.0" encoding="UTF-8"?>
            <tvshow><title>港湾灯火</title><year>2021</year></tvshow>
            """.write(to: seriesDir.appendingPathComponent("tvshow.nfo"), atomically: true, encoding: .utf8)

        var inserted: [(id: Int64, url: URL)] = []
        for ep in 1...20 {
            let name = String(format: "Harbor Lights S01E%02d.mkv", ep)
            let fileURL = seriesDir.appendingPathComponent(name)
            try Data([0x00]).write(to: fileURL)
            let row = try rig.insert(name, daysAgo: Double(21 - ep), duration: 1_440, position: 300, folder: seriesDir.path)
            inserted.append(row)
        }

        let builder = HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false })
        let homeStore = FlayerHomeModelStore(library: rig.library, builder: builder)
        defer { homeStore.reader.close() }
        await homeStore.refreshAndWait()
        let seriesBefore = try #require(homeStore.model.allTitles.first { $0.kind == .series })
        #expect(homeStore.model.allTitles.count == 1)
        #expect(seriesBefore.items.count == 20)
        let originalSeriesKey = seriesBefore.key

        let seriesItems = seriesBefore.items.map { ArtworkItem(mediaID: $0.id, url: $0.url, libraryTitle: $0.title) }
        _ = await resolver.resolve(seriesKey: originalSeriesKey, items: seriesItems, onlineAllowed: false)
        // First 16 items got NFO identities, yet every stored seriesKey stays on Home's name key.
        let firstStored = try #require(artworkStore.identity(mediaID: seriesItems[0].mediaID!))
        #expect(firstStored.source == .nfo)
        #expect(firstStored.seriesKey == originalSeriesKey)

        await homeStore.refreshAndWait()
        #expect(homeStore.model.allTitles.count == 1, "series with >16 episodes and differing tvshow.nfo stays one Home title")
        #expect(homeStore.model.allTitles[0].key == originalSeriesKey)
        #expect(homeStore.model.allTitles[0].items.count == 20)

        // 2. Film with a movie.nfo whose title differs keeps its Home key and artwork row.
        let filmDir = rig.root.appendingPathComponent("Silent Harbor (2019)", isDirectory: true)
        try FileManager.default.createDirectory(at: filmDir, withIntermediateDirectories: true)
        try """
            <?xml version="1.0" encoding="UTF-8"?>
            <movie><title>寂静港湾</title><year>2019</year></movie>
            """.write(to: filmDir.appendingPathComponent("movie.nfo"), atomically: true, encoding: .utf8)
        let filmName = "Silent Harbor (2019).mkv"
        try Data([0x00]).write(to: filmDir.appendingPathComponent(filmName))
        let filmRow = try rig.insert(filmName, daysAgo: 1, duration: 5_400, position: 600, folder: filmDir.path)

        await homeStore.refreshAndWait()
        let filmBefore = try #require(homeStore.model.allTitles.first { $0.mediaIDs.contains(filmRow.id) })
        let originalFilmKey = filmBefore.key

        _ = await resolver.resolve(seriesKey: originalFilmKey,
                                   items: [ArtworkItem(mediaID: filmRow.id, url: filmRow.url, libraryTitle: filmBefore.displayTitle)],
                                   onlineAllowed: false)
        let filmIdentity = try #require(artworkStore.identity(mediaID: filmRow.id))
        #expect(filmIdentity.source == .nfo)
        #expect(filmIdentity.seriesKey == originalFilmKey)
        #expect(artworkStore.record(forKey: originalFilmKey) != nil)

        await homeStore.refreshAndWait()
        let filmAfter = try #require(homeStore.model.allTitles.first { $0.mediaIDs.contains(filmRow.id) })
        #expect(filmAfter.key == originalFilmKey, "film with differing movie.nfo keeps its Home key")
    }

    @Test func unusableStemWithoutNameTitleKeepsUntitledHomeKey() async throws {
        let rig = try HomeLibraryRig(label: "unusable-stem-key")
        defer { rig.finish() }
        let dir = rig.root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("video.mkv")
        try Data([0x00]).write(to: fileURL)
        let row = try rig.insert("video.mkv", daysAgo: 1, duration: 1_200, position: 200, folder: dir.path)

        let builder = HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false })
        let homeStore = FlayerHomeModelStore(library: rig.library, builder: builder)
        defer { homeStore.reader.close() }
        await homeStore.refreshAndWait()
        let before = try #require(homeStore.model.allTitles.first)
        #expect(before.key.hasPrefix("untitled-"))

        let artworkStore = try #require(rig.library.artworkStore)
        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))
        _ = await resolver.resolve(seriesKey: before.key,
                                   items: [ArtworkItem(mediaID: row.id, url: row.url, libraryTitle: before.displayTitle)],
                                   onlineAllowed: false)
        #expect(artworkStore.identity(mediaID: row.id)?.seriesKey == before.key)
        #expect(artworkStore.record(forKey: before.key) != nil)

        await homeStore.refreshAndWait()
        let after = try #require(homeStore.model.allTitles.first)
        #expect(after.key == before.key, "unusable stem keeps its untitled- Home key and artwork row")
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

    @Test func seriesWithEpisodesRecapsAndOVAsStaysOneHomeTitleBeforeAndAfterHealing() async throws {
        let rig = try HomeLibraryRig(label: "series-specials-one-title")
        defer { rig.finish() }
        let s01Dir = rig.root.appendingPathComponent("动漫/（2006）星环战记/S01", isDirectory: true)
        try FileManager.default.createDirectory(at: s01Dir, withIntermediateDirectories: true)

        var inserted: [(id: Int64, url: URL)] = []
        for ep in 1...25 {
            let name = String(format: "【S01】【%02d】【第%02d章】【HEVC 3840×2160P FLAC】.mkv", ep, ep)
            try Data([0x00]).write(to: s01Dir.appendingPathComponent(name))
            let row = try rig.insert(name, daysAgo: Double(30 - ep), duration: 1_440, watched: true, folder: s01Dir.path)
            inserted.append(row)
        }
        let recap85Name = "【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv"
        let recap175Name = "【S01】【17.5】【面具 の 真相】【HEVC 3840×2160P FLAC】.mkv"
        let ovaEmptyName = "【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv"
        let ovaTitledName = "【S01】【OVA】【星之梦境】【HEVC 3840×2160P FLAC】星之梦境.mkv"
        for name in [recap85Name, recap175Name, ovaEmptyName, ovaTitledName] {
            try Data([0x00]).write(to: s01Dir.appendingPathComponent(name))
        }
        let recap85 = try rig.insert(recap85Name, daysAgo: 1, duration: 1_440, position: 600, folder: s01Dir.path)
        let recap175 = try rig.insert(recap175Name, daysAgo: 2, duration: 1_440, watched: true, folder: s01Dir.path)
        let ovaEmpty = try rig.insert(ovaEmptyName, daysAgo: 3, duration: 1_440, watched: true, folder: s01Dir.path)
        let ovaTitled = try rig.insert(ovaTitledName, daysAgo: 4, duration: 1_440, watched: true, folder: s01Dir.path)
        inserted.append(contentsOf: [recap85, recap175, ovaEmpty, ovaTitled])

        let builder = HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false })
        let homeStore = FlayerHomeModelStore(library: rig.library, builder: builder)
        defer { homeStore.reader.close() }

        // 1. Fresh parse: exactly one Home title with one key and all 29 items.
        await homeStore.refreshAndWait()
        #expect(homeStore.model.allTitles.count == 1)
        let freshTitle = try #require(homeStore.model.allTitles.first)
        #expect(freshTitle.key == "星环战记|2006" && freshTitle.items.count == 29 && freshTitle.kind == .series)
        FlayerL10n.$override.withValue(.zhHans) { #expect(freshTitle.captionText == "特别篇 · 第 8.5 集") }

        // 2. Seed stale `.name` identities for BOTH recaps and BOTH OVAs (kind = episode, season = 1, episode = nil).
        let artworkStore = try #require(rig.library.artworkStore)
        let staleSpecs: [(Int64, String?)] = [
            (recap85.id, "面具 の 轨迹"),
            (recap175.id, "面具 の 真相"),
            (ovaEmpty.id, nil),
            (ovaTitled.id, "星之梦境"),
        ]
        for (id, epTitle) in staleSpecs {
            var staleParsed = ParsedMediaTitle()
            staleParsed.title = "星环战记"
            staleParsed.year = 2006
            staleParsed.season = 1
            staleParsed.episode = nil
            staleParsed.episodeTitle = epTitle
            staleParsed.kind = .episode
            var record = MediaIdentityRecord(mediaID: id, parsed: staleParsed, source: .name)
            record.seriesKey = "星环战记|2006"
            try artworkStore.saveIdentity(record)
        }

        // Before resolver rewrites DB rows: Home heals recaps and OVAs in-memory and keeps one title with one key.
        await homeStore.refreshAndWait()
        #expect(homeStore.model.allTitles.count == 1)
        let beforeHeal = try #require(homeStore.model.allTitles.first)
        #expect(beforeHeal.key == "星环战记|2006" && beforeHeal.items.count == 29)
        #expect(beforeHeal.resumeItem.id == recap85.id && beforeHeal.resumeItem.season == 0)
        for specialID in [recap85.id, recap175.id, ovaEmpty.id, ovaTitled.id] {
            #expect(beforeHeal.items.first { $0.id == specialID }?.season == 0, "stale special \(specialID) heals to season 0")
        }
        FlayerL10n.$override.withValue(.zhHans) { #expect(beforeHeal.captionText == "特别篇 · 第 8.5 集") }

        // 3. After ArtworkResolver persists refreshed identities: still one title with one key.
        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))
        let itemsToResolve = [recap85, recap175, ovaEmpty, ovaTitled].map { ArtworkItem(mediaID: $0.id, url: $0.url) }
        _ = await resolver.resolve(seriesKey: beforeHeal.key, items: itemsToResolve, onlineAllowed: false)
        for specialID in [recap85.id, recap175.id, ovaEmpty.id, ovaTitled.id] {
            #expect(artworkStore.identity(mediaID: specialID)?.kind == .special)
            #expect(artworkStore.identity(mediaID: specialID)?.season == 0)
            #expect(artworkStore.identity(mediaID: specialID)?.seriesKey == "星环战记|2006")
        }

        await homeStore.refreshAndWait()
        #expect(homeStore.model.allTitles.count == 1)
        let afterHeal = try #require(homeStore.model.allTitles.first)
        #expect(afterHeal.key == "星环战记|2006" && afterHeal.items.count == 29)
        FlayerL10n.$override.withValue(.zhHans) { #expect(afterHeal.captionText == "特别篇 · 第 8.5 集") }
    }
}

private final class MainThreadWitness: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0, main = 0
    func note() { lock.lock(); total += 1; if Thread.isMainThread { main += 1 }; lock.unlock() }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return total }
    var onMain: Int { lock.lock(); defer { lock.unlock() }; return main }
}
