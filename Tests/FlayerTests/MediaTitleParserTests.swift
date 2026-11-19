import Foundation
import Testing
@testable import Flayer

/// The 95 rows come from the research table for file name parsing (all titles invented). Where a row
/// contradicted the rules R1-R7 the rule was kept and the row corrected; see the notes beside such rows.
@Suite("Media title parser")
struct MediaTitleParserTests {
    struct Row: Sendable {
        let n: Int
        let input: String
        let title: String
        let year: String?
        let season: String?
        let episode: String?
        let kind: MediaTitleKind
        var alt: String?
        var edition: String?
        var yearCandidate: Int?
        var part: Int?
        var ids: [String: String] = [:]
        var episodeTitle: String?
        var airDate: String?
        var episodeCount: Int?
        var abs = false
        var seriesMovie = false
        var recorded: String?
        var guess: MediaKindGuess?

        init(_ n: Int, _ input: String, _ title: String, _ year: String?, _ season: String?, _ episode: String?, _ kind: MediaTitleKind,
             alt: String? = nil, edition: String? = nil, yearCandidate: Int? = nil, part: Int? = nil, ids: [String: String] = [:],
             episodeTitle: String? = nil, airDate: String? = nil, episodeCount: Int? = nil, abs: Bool = false,
             seriesMovie: Bool = false, recorded: String? = nil, guess: MediaKindGuess? = nil) {
            self.n = n; self.input = input; self.title = title; self.year = year; self.season = season; self.episode = episode; self.kind = kind
            self.alt = alt; self.edition = edition; self.yearCandidate = yearCandidate; self.part = part; self.ids = ids
            self.episodeTitle = episodeTitle; self.airDate = airDate; self.episodeCount = episodeCount; self.abs = abs
            self.seriesMovie = seriesMovie; self.recorded = recorded; self.guess = guess
        }
    }

    static func range(_ text: String?) -> (Int?, Int?) {
        guard let text else { return (nil, nil) }
        let parts = text.split(separator: "-").compactMap { Int($0) }
        return (parts.first, parts.count > 1 ? parts[1] : nil)
    }

    static let table: [Row] = [
        Row(1, "Silent Harbor (2014) 1080p BluRay x264-GRP.mkv", "Silent Harbor", "2014", nil, nil, .movie, guess: .film),
        Row(2, "Silent.Harbor.2014.1080p.WEB-DL.DDP5.1.H264.mkv", "Silent Harbor", "2014", nil, nil, .movie, guess: .film),
        Row(3, "Silent_Harbor_[2014]_720p.mp4", "Silent Harbor", "2014", nil, nil, .movie),
        Row(4, "Silent Harbor.mkv", "Silent Harbor", nil, nil, nil, .movie, guess: .film),
        Row(5, "The Last Lantern 2160p UHD HDR10 HEVC.mkv", "The Last Lantern", nil, nil, nil, .movie),
        Row(6, "Blue Meridian (1999) [Director's Cut].mkv", "Blue Meridian", "1999", nil, nil, .movie, edition: "Director's Cut"),
        Row(7, "Blue.Meridian.1999.REMASTERED.1080p.mkv", "Blue Meridian", "1999", nil, nil, .movie, edition: "REMASTERED"),
        Row(8, "Mission 1984 (2012).mkv", "Mission 1984", "2012", nil, nil, .movie),
        Row(9, "Mission 1984.mkv", "Mission 1984", nil, nil, nil, .movie, yearCandidate: 1984),
        Row(10, "Mission.1984.1080p.mkv", "Mission", "1984", nil, nil, .movie),
        Row(11, "2001.mkv", "2001", nil, nil, nil, .movie),
        Row(12, "2001 Night Orbit (1968).mkv", "2001 Night Orbit", "1968", nil, nil, .movie),
        Row(13, "9 (2009).mkv", "9", "2009", nil, nil, .movie),
        Row(14, "404.2019.720p.mkv", "404", "2019", nil, nil, .movie),
        Row(15, "1917 Crossing.2019.mkv", "1917 Crossing", "2019", nil, nil, .movie),
        Row(16, "Iron Garden Part 1 (2010).mkv", "Iron Garden", "2010", nil, nil, .movie, part: 1, guess: .film),
        Row(17, "Iron Garden - Part 2 (2011).mkv", "Iron Garden", "2011", nil, nil, .movie, part: 2),
        Row(18, "Iron Garden 2 (2013).mkv", "Iron Garden 2", "2013", nil, nil, .movie),
        Row(19, "Iron.Garden.CD1.mkv", "Iron Garden", nil, nil, nil, .movie, part: 1),
        Row(20, "Quiet Orchard (2020) {tmdb-12345}.mkv", "Quiet Orchard", "2020", nil, nil, .movie, ids: ["tmdb": "12345"], guess: .film),
        Row(21, "Quiet Orchard (2020) [imdbid-tt0123456].mkv", "Quiet Orchard", "2020", nil, nil, .movie, ids: ["imdb": "tt0123456"]),
        Row(22, "Quiet Orchard [tmdbid=12345].mkv", "Quiet Orchard", nil, nil, nil, .movie, ids: ["tmdb": "12345"]),
        Row(23, "寂静果园 ／ Quiet Orchard (2020) 1080p.mkv", "寂静果园", "2020", nil, nil, .movie, alt: "Quiet Orchard"),
        Row(24, "Quiet.Orchard.AKA.Hush.Garden.2020.mkv", "Quiet Orchard", "2020", nil, nil, .movie, alt: "Hush Garden"),
        Row(25, "寂静果园.Quiet.Orchard.2020.1080p.WEB-DL.国语中字.mkv", "寂静果园", "2020", nil, nil, .movie, alt: "Quiet Orchard"),
        Row(26, "寂静果园 2020 国语 中字 1080P.mp4", "寂静果园", "2020", nil, nil, .movie),
        Row(27, "【影视】寂静果园（2020）.mkv", "寂静果园", "2020", nil, nil, .movie),
        Row(28, "[某某字幕组] 寂静果园 (2020) [1080p][简繁中字].mkv", "寂静果园", "2020", nil, nil, .movie),
        Row(29, "寂静果园：重逢（2021）.mp4", "寂静果园：重逢", "2021", nil, nil, .movie),
        Row(30, "Hush！Garden！(2018).mkv", "Hush! Garden!", "2018", nil, nil, .movie),
        Row(31, "Blue Meridian [Dolby Vision] [Atmos].mkv", "Blue Meridian", nil, nil, nil, .movie),
        Row(32, "Blue.Meridian.2019.PROPER.REPACK.1080p.BluRay.REMUX.AVC.DTS-HD.MA.5.1-GRP.mkv", "Blue Meridian", "2019", nil, nil, .movie),
        Row(33, "Blue Meridian (2019) - 1080p.mkv", "Blue Meridian", "2019", nil, nil, .movie),
        Row(34, "Blue Meridian (2019) 国粤双语.mkv", "Blue Meridian", "2019", nil, nil, .movie),
        Row(35, "Blue Meridian 2019 HDR.mkv", "Blue Meridian", "2019", nil, nil, .movie),
        Row(36, "Alien Tide 3D HSBS (2012).mkv", "Alien Tide", "2012", nil, nil, .movie),
        Row(37, "Alien Tide (2012) IMAX.mkv", "Alien Tide", "2012", nil, nil, .movie, edition: "IMAX"),
        Row(38, "Blue Ray Boys (2005).mkv", "Blue Ray Boys", "2005", nil, nil, .movie),
        Row(39, "HD Dreams (2001).mkv", "HD Dreams", "2001", nil, nil, .movie),
        Row(40, "Mr. Nobodyville.2009.mkv", "Mr Nobodyville", "2009", nil, nil, .movie),
        Row(41, "A.B.C.Murders.2012.mkv", "A.B.C. Murders", "2012", nil, nil, .movie),
        Row(42, "(2014) Silent Harbor.mkv", "Silent Harbor", "2014", nil, nil, .movie, guess: .film),
        Row(43, "2014 - Silent Harbor.mkv", "Silent Harbor", "2014", nil, nil, .movie),
        Row(44, "[2014] Silent Harbor 720p.mkv", "Silent Harbor", "2014", nil, nil, .movie),
        Row(45, "Silent Harbor (2014)-trailer.mkv", "Silent Harbor", "2014", nil, nil, .extra),
        Row(46, "Episode of Tides (2016).mkv", "Episode of Tides", "2016", nil, nil, .movie),
        Row(47, "Season of Glass (2016).mkv", "Season of Glass", "2016", nil, nil, .movie),
        Row(48, "Night Shift S01E05.mkv", "Night Shift", nil, "1", "5", .episode, guess: .series),
        Row(49, "Night.Shift.S01E05.720p.HDTV.x264-GRP.mkv", "Night Shift", nil, "1", "5", .episode, guess: .series),
        Row(50, "Night Shift - 1x05 - The Long Wait.mkv", "Night Shift", nil, "1", "5", .episode, episodeTitle: "The Long Wait", guess: .series),
        Row(51, "night_shift_s1e5.avi", "night shift", nil, "1", "5", .episode),
        Row(52, "Night Shift S01E05E06.mkv", "Night Shift", nil, "1", "5-6", .episode, guess: .series),
        Row(53, "Night Shift S01E05-E06.mkv", "Night Shift", nil, "1", "5-6", .episode),
        Row(54, "Night Shift S01E05-06.mkv", "Night Shift", nil, "1", "5-6", .episode),
        Row(55, "Night Shift (2015)/Season 01/Night Shift - 05.mkv", "Night Shift", "2015", "1", "5", .episode, guess: .series),
        Row(56, "Night Shift/Season 2/E07.mkv", "Night Shift", nil, "2", "7", .episode, guess: .series),
        // Corrected row (R2): a name made only of digits is text, never an episode number. The folder still gives
        // the season and the series title; "105" is kept as the episode title.
        Row(57, "Night Shift/Season 1/105.mkv", "Night Shift", nil, "1", nil, .episode, episodeTitle: "105"),
        Row(58, "Night Shift S00E03 Making Of.mkv", "Night Shift", nil, "0", "3", .special, episodeTitle: "Making Of"),
        Row(59, "Night Shift/Specials/Behind the Scenes.mkv", "Night Shift", nil, "0", nil, .special, episodeTitle: "Behind the Scenes"),
        Row(60, "Night Shift Season 2 Episode 4.mkv", "Night Shift", nil, "2", "4", .episode, guess: .series),
        Row(61, "Night Shift S02.Complete.1080p.BluRay/", "Night Shift", nil, "2", nil, .seriesFolder),
        Row(62, "Night Shift (2015) Season 1-3 Complete/", "Night Shift", "2015", "1-3", nil, .seriesFolder),
        Row(63, "Late Desk 2021-03-14.mkv", "Late Desk", nil, nil, nil, .episode, airDate: "2021-03-14"),
        Row(64, "Late Desk 2021.03.14.720p.mkv", "Late Desk", nil, nil, nil, .episode, airDate: "2021-03-14"),
        Row(65, "Night Shift (2015) S01E05.mkv", "Night Shift", "2015", "1", "5", .episode, guess: .series),
        Row(66, "24 Hours S02E03.mkv", "24 Hours", nil, "2", "3", .episode),
        Row(67, "1857 Frontier S01E02.mkv", "1857 Frontier", nil, "1", "2", .episode),
        Row(68, "404 S01E01.mkv", "404", nil, "1", "1", .episode),
        Row(69, "暗夜值班 第05集.mkv", "暗夜值班", nil, nil, "5", .episode, guess: .series),
        Row(70, "暗夜值班.第二季.第05集.mp4", "暗夜值班", nil, "2", "5", .episode, guess: .series),
        Row(71, "暗夜值班 第一季 全集/", "暗夜值班", nil, "1", nil, .seriesFolder),
        Row(72, "暗夜值班 全12集 1080p/", "暗夜值班", nil, nil, nil, .seriesFolder, episodeCount: 12),
        Row(73, "暗夜值班 EP05.mkv", "暗夜值班", nil, nil, "5", .episode, guess: .series),
        Row(74, "[某某字幕组][暗夜值班][05][1080p][简繁内封].mkv", "暗夜值班", nil, nil, "5", .episode, abs: true, guess: .anime),
        Row(75, "[某某字幕组] 暗夜值班 - 05 [WebRip 1080p HEVC-10bit AAC].mkv", "暗夜值班", nil, nil, "5", .episode, abs: true, guess: .anime),
        Row(76, "[某某字幕组] Night Shift - 05v2 [1080p].mkv", "Night Shift", nil, nil, "5", .episode, abs: true, guess: .anime),
        Row(77, "[某某字幕组] Night Shift S2 - 05 (BD 1080p x265 FLAC) [ABCD1234].mkv", "Night Shift", nil, "2", "5", .episode, guess: .anime),
        Row(78, "[某某字幕组] Long Road Home - 142 [1080p].mkv", "Long Road Home", nil, nil, "142", .episode, abs: true, guess: .anime),
        Row(79, "[某某字幕组] Long Road Home OVA 02 [1080p].mkv", "Long Road Home", nil, "0", "2", .special, guess: .anime),
        Row(80, "[某某字幕组] Long Road Home - SP01.mkv", "Long Road Home", nil, "0", "1", .special, guess: .anime),
        Row(81, "[某某字幕组] Long Road Home NCOP1 [1080p].mkv", "Long Road Home", nil, nil, nil, .extra, guess: .anime),
        Row(82, "暗夜值班　第０５集.mkv", "暗夜值班", nil, nil, "5", .episode),
        Row(83, "暗夜值班 第五集.mkv", "暗夜值班", nil, nil, "5", .episode),
        Row(84, "暗夜值班 第十二集.mkv", "暗夜值班", nil, nil, "12", .episode),
        Row(85, "暗夜值班 第二十三集.mkv", "暗夜值班", nil, nil, "23", .episode),
        Row(86, "暗夜值班 第1季 第05-06集.mkv", "暗夜值班", nil, "1", "5-6", .episode),
        Row(87, "暗夜值班 S01E05 国语 中字 HD1080P.mkv", "暗夜值班", nil, "1", "5", .episode, guess: .series),
        Row(88, "暗夜值班.EP05.HD1080P.国语中字.mkv", "暗夜值班", nil, nil, "5", .episode, guess: .series),
        Row(89, "暗夜值班 剧场版 (2019).mkv", "暗夜值班", "2019", nil, nil, .movie, seriesMovie: true),
        Row(90, "Night Shift The Movie (2019).mkv", "Night Shift The Movie", "2019", nil, nil, .movie),
        Row(91, "Night Shift S01E05 Part 2.mkv", "Night Shift", nil, "1", "5", .episode, part: 2),
        Row(92, "Night Shift 1080p.mkv", "Night Shift", nil, nil, nil, .movie),
        Row(93, "a1b2c3d4e5f6.mkv", "", nil, nil, nil, .unknown),
        Row(94, "VID_20240315_142233.mp4", "", nil, nil, nil, .homeVideo, recorded: "2024-03-15"),
        Row(95, "Screen Recording 2024-03-15 at 14.22.33.mov", "", nil, nil, nil, .recording, recorded: "2024-03-15"),
    ]

    @Test func tableHasAllNinetyFiveRows() {
        #expect(Self.table.count == 95)
        #expect(Self.table.map(\.n) == Array(1...95))
    }

    @Test func everyRowOfTheTable() {
        var failures: [String] = []
        for row in Self.table {
            let parsed = MediaTitleParser.parse(path: row.input)
            var problems: [String] = []
            func check<T: Equatable>(_ name: String, _ got: T, _ want: T) { if got != want { problems.append("\(name): got \(got), want \(want)") } }
            check("title", parsed.title, row.title)
            check("year", parsed.year, row.year.flatMap { Int($0) })
            let (season, seasonEnd) = Self.range(row.season)
            let (episode, episodeEnd) = Self.range(row.episode)
            check("season", parsed.season, season)
            check("seasonEnd", parsed.seasonEnd, seasonEnd)
            check("episode", parsed.episode, episode)
            check("episodeEnd", parsed.episodeEnd, episodeEnd)
            check("kind", parsed.kind, row.kind)
            check("alt", parsed.alternateTitle, row.alt)
            check("edition", parsed.edition, row.edition)
            check("yearCandidate", parsed.yearCandidate, row.yearCandidate)
            check("part", parsed.part, row.part)
            check("ids", parsed.providerIDs, row.ids)
            check("episodeTitle", parsed.episodeTitle, row.episodeTitle)
            check("airDate", parsed.airDate, row.airDate)
            check("episodeCount", parsed.episodeCount, row.episodeCount)
            check("abs", parsed.isAbsoluteEpisode, row.abs)
            check("seriesMovie", parsed.isSeriesMovie, row.seriesMovie)
            check("recorded", parsed.recordedDate, row.recorded)
            if let guess = row.guess { check("guess", parsed.kindGuess, guess) }
            if !problems.isEmpty { failures.append("row \(row.n) \(row.input)\n    " + problems.joined(separator: "\n    ")) }
        }
        #expect(failures.isEmpty, Comment(rawValue: "\(failures.count) rows differ:\n" + failures.joined(separator: "\n")))
    }

    // MARK: Rules and context beyond the table

    @Test func rulesR1ToR7() {
        // R1: bracketed year always; bare year before a tag; bare year ending a dotted name; bare trailing number in a spaced name stays.
        #expect(MediaTitleParser.parse(path: "Silent Harbor [2014].mkv").year == 2014)
        #expect(MediaTitleParser.parse(path: "Silent Harbor 2014 1080p.mkv").year == 2014)
        #expect(MediaTitleParser.parse(path: "Silent.Harbor.2014.mkv").year == 2014)
        let trailing = MediaTitleParser.parse(path: "Silent Harbor 2014.mkv")
        #expect(trailing.year == nil && trailing.title == "Silent Harbor 2014" && trailing.yearCandidate == 2014)
        // R2 / R3
        #expect(MediaTitleParser.parse(path: "1999.mkv").title == "1999")
        #expect(MediaTitleParser.parse(path: "1999 Revisited.mkv").year == nil)
        // R4
        #expect(MediaTitleParser.parse(path: "HD Dreams 1080p.mkv").title == "HD Dreams")
        #expect(MediaTitleParser.parse(path: "The Web of Lies (2010).mkv").title == "The Web of Lies")
        // R5
        #expect(MediaTitleParser.parse(path: "Season Finale Night.mkv").season == nil)
        #expect(MediaTitleParser.parse(path: "Episode Zero.mkv").episode == nil)
        // R6 / R7
        let single = MediaTitleParser.parse(path: "Night Shift E09.mkv")
        #expect(single.season == nil && single.episode == 9)
        let range = MediaTitleParser.parse(path: "Night Shift S01E05E06E07.mkv")
        #expect(range.episode == 5 && range.episodeEnd == 7)
    }

    @Test func parentFolderSuppliesYearAndTitleOnlyWhereTheNameIsSilent() {
        // Film in its own folder: the folder's year fills a name that has none.
        let film = MediaTitleParser.parse(path: "Films/Silent Harbor (2014)/Silent Harbor.mkv")
        #expect(film.title == "Silent Harbor" && film.year == 2014 && film.kind == .movie)
        // A name with a title keeps it even when the folder says something else.
        let other = MediaTitleParser.parse(path: "Downloads/Quiet Orchard (2020)/Hush Garden.mkv")
        #expect(other.title == "Hush Garden" && other.year == nil)
        // A hash-like file name inside a folder that carries a year takes the folder's title.
        let hashed = MediaTitleParser.parse(path: "Films/Quiet Orchard (2020)/a1b2c3d4e5f6.mkv")
        #expect(hashed.title == "Quiet Orchard" && hashed.year == 2020)
        // ... but a plain folder such as "Downloads" never becomes a title.
        let loose = MediaTitleParser.parse(path: "Downloads/a1b2c3d4e5f6.mkv")
        #expect(loose.title.isEmpty && loose.kind == .unknown)
        // Episode in a season pack folder.
        let pack = MediaTitleParser.parse(path: "Night Shift S02 Complete/E05.mkv")
        #expect(pack.title == "Night Shift" && pack.season == 2 && pack.episode == 5)
    }

    @Test func urlOverloadUsesTwoParentFolders() {
        let url = URL(fileURLWithPath: "/Volumes/Share/Night Shift (2015)/Season 02/E07.mkv")
        let parsed = MediaTitleParser.parse(url: url)
        #expect(parsed.title == "Night Shift" && parsed.year == 2015 && parsed.season == 2 && parsed.episode == 7)
        #expect(parsed.titleKey == "nightshift|2015")
    }

    @Test func titleKeyFoldsCaseWidthPunctuationAndDiacritics() {
        #expect(MediaTitleParser.titleKey(title: "Night Shift", year: 2015) == "nightshift|2015")
        #expect(MediaTitleParser.titleKey(title: "NIGHT-SHIFT!", year: 2015) == "nightshift|2015")
        #expect(MediaTitleParser.titleKey(title: "Ｎight Ｓhift", year: nil) == "nightshift")
        #expect(MediaTitleParser.titleKey(title: "Café Étoile", year: nil) == "cafeetoile")
        #expect(MediaTitleParser.titleKey(title: "寂静果园：重逢", year: 2021) == MediaTitleParser.titleKey(title: "寂静果园:重逢", year: 2021))
        #expect(MediaTitleParser.titleKey(title: "A.B.C. Murders", year: nil) == MediaTitleParser.titleKey(title: "ABC Murders", year: nil))
        #expect(MediaTitleParser.titleKey(title: "?!", year: 2000) == "", "A name with no letters has no key")
    }

    @Test func seriesKeyIsTheSameForEveryEpisode() {
        let keys = ["Night Shift S01E05.mkv", "night.shift.s01e06.720p.mkv", "Night Shift - 1x07 - Name.mkv", "NIGHT SHIFT S02E01 1080p WEB-DL.mkv"]
            .map { MediaTitleParser.parse(path: $0).titleKey }
        #expect(Set(keys) == ["nightshift"])
    }

    @Test func hostileNamesNeitherCrashNorStall() {
        let started = Date()
        let samples = [String(repeating: "(", count: 100_000), String(repeating: "[a ", count: 20_000), String(repeating: "第", count: 50_000),
                       String(repeating: "S01E01", count: 10_000), "", "/", "////", ".mkv", ".", "-", "（）【】", String(repeating: "x.", count: 100_000)]
        for sample in samples { _ = MediaTitleParser.parse(path: sample); _ = MediaTitleParser.parse(path: sample + "/") }
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("abc XYZ 0123456789.-_[](){}第集季S E p x/\u{3000}！：1080pS01E02")
        for _ in 0..<2000 {
            let length = Int.random(in: 0..<60, using: &generator)
            let text = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
            _ = MediaTitleParser.parse(path: text)
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func kindGuessSeparatesFilmSeriesAndAnime() {
        #expect(MediaTitleParser.parse(path: "Silent Harbor (2014).mkv").kindGuess == .film)
        #expect(MediaTitleParser.parse(path: "Night Shift S01E05.mkv").kindGuess == .series)
        #expect(MediaTitleParser.parse(path: "[Group] Long Road Home - 07 [1080p].mkv").kindGuess == .anime)
        #expect(MediaTitleParser.parse(path: "VID_20240315_142233.mp4").kindGuess == .unknown)
    }

    @Test func languageWordAfterTheYearEndsTheTitle() {
        for (name, title, year) in [("Silent.Harbor.2014.KOREAN.1080p.BluRay.x265.mkv", "Silent Harbor", "2014"),
                                    ("Green.Door.2001.FRENCH.mkv", "Green Door", "2001"),
                                    ("Paper Moon 2019 MULTi 1080p.mkv", "Paper Moon", "2019"),
                                    ("Iron.Lantern.2004.CHINESE.mkv", "Iron Lantern", "2004")] {
            let parsed = MediaTitleParser.parse(name: name)
            #expect(parsed.title == title, "\(name)")
            #expect(parsed.year == Int(year), "\(name)")
        }
        // A language word inside a title is not a tag.
        #expect(MediaTitleParser.parse(name: "The Korean Job.mkv").title == "The Korean Job")
    }

    @Test func yearAfterAClosingDashIsTheYear() {
        let parsed = MediaTitleParser.parse(name: "Quiet Garden - 2019.mkv")
        #expect(parsed.title == "Quiet Garden")
        #expect(parsed.year == 2019)
    }

    /// A number later than the upper bound is never a release year, in any rule. The bound is passed in, so the
    /// table does not depend on the calendar.
    @Test func aNumberBeyondTheUpperBoundIsNotAYear() {
        let bound = 2027
        let table: [(name: String, title: String, year: Int?)] = [
            ("Blade Runner - 2049.mkv", "Blade Runner - 2049", nil),
            ("Blade.Runner.2049.2017.1080p.BluRay.mkv", "Blade Runner 2049", 2017),
            ("Some Film - 2019.mkv", "Some Film", 2019),
            ("Mirror.Sector.2040.1080p.BluRay.mkv", "Mirror Sector 2040", nil),
            ("Mirror.Sector.2040.mkv", "Mirror Sector 2040", nil),
            ("Mirror.Sector.2027.1080p.BluRay.mkv", "Mirror Sector", 2027),
            ("Mirror.Sector.2028.1080p.BluRay.mkv", "Mirror Sector 2028", nil),
            ("Mirror Sector (2040).mkv", "Mirror Sector", nil),
            ("2049 - Mirror Sector.mkv", "2049 - Mirror Sector", nil),
        ]
        for row in table {
            let parsed = MediaTitleParser.parse(name: row.name, maxYear: bound)
            #expect(parsed.title == row.title, "\(row.name): title \(parsed.title)")
            #expect(parsed.year == row.year, "\(row.name): year \(String(describing: parsed.year))")
        }
    }

    @Test func theDefaultUpperBoundIsNextYear() {
        let date = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15
        #expect(MediaTitleParser.defaultMaxYear(now: date) == 2028)
    }

    @Test func cameraAndAppExportNamesAreHomeVideosWithNoTitle() {
        for name in ["IMG_4821.MOV", "DSC_0033.mp4", "MVI_1234.mp4", "GOPR0123.MP4", "DJI_0042.mp4", "WeChat_20240305101500.mp4",
                     "mmexport1700000000000.mp4", "wx_camera_1700000000.mp4"] {
            let parsed = MediaTitleParser.parse(name: name)
            #expect(parsed.kind == .homeVideo, "\(name)")
            #expect(parsed.title.isEmpty, "\(name)")
            #expect(parsed.kindGuess == .unknown, "\(name)")
        }
        // A real title that merely starts like a camera prefix stays a title.
        #expect(MediaTitleParser.parse(name: "Image Of Home 2012.mkv").kind == .movie)
    }

    @Test func broadcastSeasonTagIsNotPartOfTheTitle() {
        let parsed = MediaTitleParser.parse(name: "\u{3010}\u{6781}\u{5F71}\u{5B57}\u{5E55}\u{793E}\u{3011} \u{2605}4\u{6708}\u{65B0}\u{756A} \u{95F4}\u{8C0D}\u{8FC7}\u{5BB6}\u{5BB6} \u{7B2C}05\u{8BDD}.mp4")
        #expect(parsed.title == "\u{95F4}\u{8C0D}\u{8FC7}\u{5BB6}\u{5BB6}")
        #expect(parsed.episode == 5)
    }
}
