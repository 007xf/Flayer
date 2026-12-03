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
        // 1 to 4 ASCII digits inside a recognised season/series folder (excluding plausible years) is an episode number.
        Row(57, "Night Shift/Season 1/105.mkv", "Night Shift", nil, "1", "105", .episode),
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

    @Test func fullyBracketedEpisodeNames() {
        struct Case {
            let path: String
            let title: String
            let season: Int?
            let episode: Int?
            let episodeTitle: String?
            let kind: MediaTitleKind
            let year: Int?
            init(_ path: String, title: String, season: Int?, episode: Int?, episodeTitle: String?, kind: MediaTitleKind, year: Int? = nil) {
                self.path = path; self.title = title; self.season = season; self.episode = episode
                self.episodeTitle = episodeTitle; self.kind = kind; self.year = year
            }
        }
        let cases: [Case] = [
            // 1. CJK brackets, season + episode + CJK title + 4K/HEVC/FLAC tag group (with parent season folder)
            Case("样例剧集/Season 1/【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv",
                 title: "样例剧集", season: 1, episode: 1, episodeTitle: "晨间集合", kind: .episode),
            // 2. ASCII brackets, season + episode + English multi-word title + tag group
            Case("Night Shift/S01/[S01][01][Title Words][1080p HEVC].mkv",
                 title: "Night Shift", season: 1, episode: 1, episodeTitle: "Title Words", kind: .episode),
            // 3. CJK brackets with S1 + E01
            Case("样例剧集 S01/【S1】【E01】【晨间集合】【1080P】.mkv",
                 title: "样例剧集", season: 1, episode: 1, episodeTitle: "晨间集合", kind: .episode),
            // 4. CJK brackets with Chinese season + Chinese episode
            Case("样例剧集/【第1季】【第01集】【晨间集合】【HEVC 10bit】.mkv",
                 title: "样例剧集", season: 1, episode: 1, episodeTitle: "晨间集合", kind: .episode),
            // 5. Episode-only bare number inside a recognised bare season folder
            Case("样例剧集/Season 1/【01】【晨间集合】【1080P】.mkv",
                 title: "样例剧集", season: 1, episode: 1, episodeTitle: "晨间集合", kind: .episode),
            // 6. Episode-only bare number inside a named season folder
            Case("样例剧集 第一季/【02】【海岸巡逻】【1080P FLAC】.mkv",
                 title: "样例剧集", season: 1, episode: 2, episodeTitle: "海岸巡逻", kind: .episode),
            // 7. Lone 【01】 without a season folder stays unrecognised
            Case("【01】.mkv",
                 title: "", season: nil, episode: nil, episodeTitle: nil, kind: .unknown),
            // 8. D1.3: leading numeric bracket followed by another bracket is episode + episodeTitle (never a release group);
            //    under stop container `Downloads`, title stays empty.
            Case("Downloads/【01】【标题】【1080P】.mkv",
                 title: "", season: nil, episode: 1, episodeTitle: "标题", kind: .episode),
            // 9. No episode title group (only technical tags and 8-hex checksums follow)
            Case("Night Shift/Season 2/[S02][07][1080p][HEVC][A1B2C3D4].mkv",
                 title: "Night Shift", season: 2, episode: 7, episodeTitle: nil, kind: .episode),
            Case("Night Shift/Season 2/[S02][08][1080p][DEADBEEF].mkv",
                 title: "Night Shift", season: 2, episode: 8, episodeTitle: nil, kind: .episode),
            Case("Night Shift/Season 2/[S02][09][1080p][12345678].mkv",
                 title: "Night Shift", season: 2, episode: 9, episodeTitle: nil, kind: .episode),
            // 10. Three-digit episode number
            Case("Long Road/S01/【S01】【105】【漫长归途】【1080P】.mkv",
                 title: "Long Road", season: 1, episode: 105, episodeTitle: "漫长归途", kind: .episode),
            // 11. Revision suffix E01v2
            Case("Night Shift/Season 1/[S01][E01v2][Pilot Revised][WEB-DL 1080p AAC].mkv",
                 title: "Night Shift", season: 1, episode: 1, episodeTitle: "Pilot Revised", kind: .episode),
            // 12. Leaf with no parent folders keeps empty title (no episode title or tags leak into title)
            Case("【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv",
                 title: "", season: 1, episode: 1, episodeTitle: "晨间集合", kind: .episode),
            // 13. Film / file with only technical tag groups must NOT become an episode (alone or in a season folder)
            Case("【1080P】【HEVC】【FLAC】.mkv",
                 title: "", season: nil, episode: nil, episodeTitle: nil, kind: .unknown),
            Case("Show/Season 1/【1080P】【HEVC】【FLAC】.mkv",
                 title: "Show", season: 1, episode: nil, episodeTitle: nil, kind: .episode),
            // 14. Year group 【2006】 must NOT become an episode (even in a season folder or after S01)
            Case("Films/【2006】【Silent Harbor】【1080P】.mkv",
                 title: "Silent Harbor", season: nil, episode: nil, episodeTitle: nil, kind: .movie, year: 2006),
            // 15. Year group 【2006】 after 【S01】 must NOT become episode 2006
            Case("Show/【S01】【2006】【1080P】.mkv",
                 title: "", season: nil, episode: nil, episodeTitle: nil, kind: .unknown, year: 2006),
            // 16. Year group 【2006】 inside a season folder must NOT become episode 2006
            Case("Show/Season 1/【2006】【1080P】.mkv",
                 title: "Show", season: 1, episode: nil, episodeTitle: nil, kind: .episode, year: 2006),
        ]

        for row in cases {
            let parsed = MediaTitleParser.parse(path: row.path, maxYear: 2027)
            #expect(parsed.title == row.title, "\(row.path): title got '\(parsed.title)' want '\(row.title)'")
            #expect(parsed.season == row.season, "\(row.path): season got \(String(describing: parsed.season)) want \(String(describing: row.season))")
            #expect(parsed.episode == row.episode, "\(row.path): episode got \(String(describing: parsed.episode)) want \(String(describing: row.episode))")
            #expect(parsed.episodeTitle == row.episodeTitle, "\(row.path): episodeTitle got \(String(describing: parsed.episodeTitle)) want \(String(describing: row.episodeTitle))")
            #expect(parsed.kind == row.kind, "\(row.path): kind got \(parsed.kind) want \(row.kind)")
            if let year = row.year {
                #expect(parsed.year == year, "\(row.path): year got \(String(describing: parsed.year)) want \(year)")
            }
        }
    }

    @Test func fullyBracketedSeriesDirectlyUnderYearPrefixedFolderAndInSeasonSubfolder() {
        let shapeA1 = "动漫/（2007）晴空物语/【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv"
        let shapeA2 = "动漫/（2007）晴空物语/【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】.mkv"
        let shapeB1 = "动漫/（2006）远山纪行/S01/【S01】【01】【启程之日】【HEVC 3840×2160P FLAC】.mkv"

        // Path form
        let a1Path = MediaTitleParser.parse(path: shapeA1, maxYear: 2027)
        let a2Path = MediaTitleParser.parse(path: shapeA2, maxYear: 2027)
        let b1Path = MediaTitleParser.parse(path: shapeB1, maxYear: 2027)
        #expect(a1Path.title == "晴空物语" && a1Path.year == 2007 && a1Path.season == 1 && a1Path.episode == 1 && a1Path.episodeTitle == "起跑的少女" && a1Path.kind == .episode)
        #expect(a2Path.title == "晴空物语" && a2Path.year == 2007 && a2Path.season == 1 && a2Path.episode == 2 && a2Path.episodeTitle == "努力的结果" && a2Path.kind == .episode)
        #expect(a1Path.titleKey == "晴空物语|2007" && a2Path.titleKey == "晴空物语|2007")
        #expect(b1Path.title == "远山纪行" && b1Path.year == 2006 && b1Path.season == 1 && b1Path.episode == 1 && b1Path.episodeTitle == "启程之日" && b1Path.kind == .episode)
        #expect(b1Path.titleKey == "远山纪行|2006")

        // File URL form
        let a1URL = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Media/" + shapeA1), maxYear: 2027)
        let a2URL = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Media/" + shapeA2), maxYear: 2027)
        let b1URL = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Media/" + shapeB1), maxYear: 2027)
        #expect(a1URL.title == "晴空物语" && a1URL.year == 2007 && a1URL.season == 1 && a1URL.episode == 1 && a1URL.episodeTitle == "起跑的少女" && a1URL.kind == .episode)
        #expect(a2URL.title == "晴空物语" && a2URL.year == 2007 && a2URL.season == 1 && a2URL.episode == 2 && a2URL.episodeTitle == "努力的结果" && a2URL.kind == .episode)
        #expect(a1URL.titleKey == "晴空物语|2007" && a2URL.titleKey == "晴空物语|2007")
        #expect(b1URL.title == "远山纪行" && b1URL.year == 2006 && b1URL.season == 1 && b1URL.episode == 1 && b1URL.episodeTitle == "启程之日" && b1URL.kind == .episode)
        #expect(b1URL.titleKey == "远山纪行|2006")
    }

    @Test func numericOnlyNamesBecomeEpisodesOnlyInsideRecognisedSeriesOrSeasonFolders() {
        let maxYear = 2027
        // Specials folder inside a recognised series folder: 01..04 become episodes 1..4 of season 0.
        for (file, expectedEp) in [("01.mkv", 1), ("1.mkv", 1), ("004.mkv", 4), ("0009.mkv", 9), ("105.mkv", 105)] {
            let special = MediaTitleParser.parse(path: "样例剧集/Specials/\(file)", maxYear: maxYear)
            #expect(special.title == "样例剧集" && special.season == 0 && special.episode == expectedEp && special.kind == .special, "\(file)")
            let cjkSpecial = MediaTitleParser.parse(path: "样例剧集/特典/\(file)", maxYear: maxYear)
            #expect(cjkSpecial.title == "样例剧集" && cjkSpecial.season == 0 && cjkSpecial.episode == expectedEp && cjkSpecial.kind == .special, "特典/\(file)")
            let season = MediaTitleParser.parse(path: "Night Shift/Season 1/\(file)", maxYear: maxYear)
            #expect(season.title == "Night Shift" && season.season == 1 && season.episode == expectedEp && season.kind == .episode, "Season 1/\(file)")
            let seriesFolder = MediaTitleParser.parse(path: "样例剧集 S01/\(file)", maxYear: maxYear)
            #expect(seriesFolder.title == "样例剧集" && seriesFolder.season == 1 && seriesFolder.episode == expectedEp && seriesFolder.kind == .episode, "S01/\(file)")
        }

        // Without a recognised series or season parent, numeric-only files stay plain files (not episodes).
        // Under D1.3 + D1.5, an opaque video stem (`01.mkv`) inside a titled folder takes that folder's title while staying non-episodic;
        // audio files (`01.mp3`) never take a folder title and keep their 0.6.1 output (S8).
        for (path, expectedTitle) in [("01.mkv", "01"), ("Downloads/01.mkv", "01"), ("Downloads/1.mkv", "1"),
                                      ("Downloads/004.mkv", "004"), ("Films/Silent Harbor (2014)/01.mkv", "Silent Harbor"),
                                      ("Soundtrack Album/01.mp3", "01"),
                                      ("Films/300.mkv", "300"), ("Films/9.mkv", "9"), ("Films/1408.mkv", "1408"),
                                      ("Downloads/2006.mkv", "2006"), ("2006.mkv", "2006")] {
            let parsed = MediaTitleParser.parse(path: path, maxYear: maxYear)
            #expect(parsed.episode == nil && parsed.season == nil && parsed.title == expectedTitle && parsed.kind == .movie, "\(path)")
        }

        // Non-year numeric films become episodes only when placed directly inside a recognised season folder.
        for (file, expectedEp) in [("300.mkv", 300), ("9.mkv", 9), ("1408.mkv", 1408)] {
            let inSeason = MediaTitleParser.parse(path: "Night Shift/Season 1/\(file)", maxYear: maxYear)
            #expect(inSeason.title == "Night Shift" && inSeason.season == 1 && inSeason.episode == expectedEp && inSeason.kind == .episode, "Season 1/\(file)")
        }

        // Five digits are never an episode, even inside a season/specials folder.
        let fiveInSeason = MediaTitleParser.parse(path: "Night Shift/Season 1/12345.mkv", maxYear: maxYear)
        #expect(fiveInSeason.episode == nil)
        let fivePlain = MediaTitleParser.parse(path: "Downloads/12345.mkv", maxYear: maxYear)
        #expect(fivePlain.episode == nil && fivePlain.title == "12345" && fivePlain.kind == .movie)

        // Four digits forming a plausible year (1900...maxYear) are never an episode, even inside a season/specials folder.
        for yearName in ["1900.mkv", "2006.mkv", "2027.mkv"] {
            let inSeason = MediaTitleParser.parse(path: "Night Shift/Season 1/\(yearName)", maxYear: maxYear)
            #expect(inSeason.episode == nil, "\(yearName) must not become an episode in a season folder")
            let inSpecials = MediaTitleParser.parse(path: "Night Shift/Specials/\(yearName)", maxYear: maxYear)
            #expect(inSpecials.episode == nil, "\(yearName) must not become an episode in a specials folder")
        }
        // A 4-digit number outside 1900...maxYear (e.g. 1001 or 2028 when maxYear=2027) is allowed in a season folder.
        #expect(MediaTitleParser.parse(path: "Night Shift/Season 1/1001.mkv", maxYear: maxYear).episode == 1001)
    }

    @Test func resolutionWxHStripsPixelDimensionsWithoutTouchingShortTitleDimensionsOrWideningSpecials() {
        let wxh = MediaTitleParser.parse(name: "Silent Harbor 1920x1080 HEVC.mkv", maxYear: 2027)
        #expect(wxh.title == "Silent Harbor" && wxh.kind == .movie)
        let uhd = MediaTitleParser.parse(name: "Silent Harbor 3840×2160P FLAC.mkv", maxYear: 2027)
        #expect(uhd.title == "Silent Harbor" && uhd.kind == .movie)
        // Small WxH like 4x4 is not a 3-4 digit pixel dimension and stays part of the title.
        let small = MediaTitleParser.parse(name: "Room 4x4 (2020).mkv", maxYear: 2027)
        #expect(small.title == "Room 4x4" && small.year == 2020 && small.kind == .movie)
        // Specials folder vocabulary stays narrow (no widening to 特典映像); 番外篇 goes to season 0 first per Addendum A3.
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "特典") == 0)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "番外") == 0)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "番外篇") == 0)
        #expect(MediaTitleParser.seasonNumber(ofFolderName: "特典映像") == nil)
    }

    @Test func bracketedFractionalRecapsAndOVASpecialsParseToSeasonZero() {
        let shape1a = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv", maxYear: 2027)
        #expect(shape1a.title == "星环战记" && shape1a.year == 2006 && shape1a.titleKey == "星环战记|2006")
        #expect(shape1a.season == 0 && shape1a.episode == nil && shape1a.fractionalEpisode == "8.5" && shape1a.specialTag == nil)
        #expect(shape1a.episodeTitle == "面具 の 轨迹" && shape1a.kind == .special)

        let shape1b = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【17.5】【面具 の 真相】【HEVC 3840×2160P FLAC】.mkv", maxYear: 2027)
        #expect(shape1b.title == "星环战记" && shape1b.year == 2006 && shape1b.titleKey == "星环战记|2006")
        #expect(shape1b.season == 0 && shape1b.episode == nil && shape1b.fractionalEpisode == "17.5" && shape1b.specialTag == nil)
        #expect(shape1b.episodeTitle == "面具 の 真相" && shape1b.kind == .special)

        let shape2 = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv", maxYear: 2027)
        #expect(shape2.title == "星环战记" && shape2.year == 2006 && shape2.titleKey == "星环战记|2006")
        #expect(shape2.season == 0 && shape2.episode == nil && shape2.fractionalEpisode == nil && shape2.specialTag == "OVA")
        #expect(shape2.episodeTitle == nil && shape2.kind == .special)

        let shape3 = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【OVA】【星之梦境】【HEVC 3840×2160P FLAC】星之梦境.mkv", maxYear: 2027)
        #expect(shape3.title == "星环战记" && shape3.year == 2006 && shape3.titleKey == "星环战记|2006")
        #expect(shape3.season == 0 && shape3.episode == nil && shape3.fractionalEpisode == nil && shape3.specialTag == "OVA")
        #expect(shape3.episodeTitle == "星之梦境" && shape3.kind == .special)

        let shape4 = MediaTitleParser.parse(path: "动漫/（2007）晴空物语/【S01】【OVA】【】【HEVC 3840×2160 FLAC】.mkv", maxYear: 2027)
        #expect(shape4.title == "晴空物语" && shape4.year == 2007 && shape4.titleKey == "晴空物语|2007")
        #expect(shape4.season == 0 && shape4.episode == nil && shape4.fractionalEpisode == nil && shape4.specialTag == "OVA")
        #expect(shape4.episodeTitle == nil && shape4.kind == .special)

        // File URL overload matches path parsing.
        let urlParsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv"), maxYear: 2027)
        #expect(urlParsed == shape1a)
    }

    @Test func additionalFractionalAndSpecialShapes() {
        // Fractional recap directly under series folder (no S01/ subfolder).
        let directRecap = MediaTitleParser.parse(path: "动漫/（2006）星环战记/【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv", maxYear: 2027)
        #expect(directRecap.title == "星环战记" && directRecap.year == 2006 && directRecap.season == 0 && directRecap.episode == nil)
        #expect(directRecap.fractionalEpisode == "8.5" && directRecap.episodeTitle == "面具 の 轨迹" && directRecap.kind == .special)

        // Empty title brackets + trailing unbracketed episode title.
        let trailingOnly = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【OVA】【】【HEVC 3840×2160P FLAC】星之梦境.mkv", maxYear: 2027)
        #expect(trailingOnly.title == "星环战记" && trailingOnly.season == 0 && trailingOnly.specialTag == "OVA" && trailingOnly.episodeTitle == "星之梦境" && trailingOnly.kind == .special)

        // Trailing episode title directly after special or fractional slot (no extra bracket group after the slot).
        let directTrailingOVA = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【OVA】星之梦境.mkv", maxYear: 2027)
        #expect(directTrailingOVA.title == "星环战记" && directTrailingOVA.year == 2006 && directTrailingOVA.season == 0 && directTrailingOVA.episode == nil)
        #expect(directTrailingOVA.specialTag == "OVA" && directTrailingOVA.episodeTitle == "星之梦境" && directTrailingOVA.kind == .special)

        let directTrailingFrac = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【08.5】面具之轨迹.mkv", maxYear: 2027)
        #expect(directTrailingFrac.title == "星环战记" && directTrailingFrac.year == 2006 && directTrailingFrac.season == 0 && directTrailingFrac.episode == nil)
        #expect(directTrailingFrac.fractionalEpisode == "8.5" && directTrailingFrac.episodeTitle == "面具之轨迹" && directTrailingFrac.kind == .special)

        // Bracketed SP, numbered OVA, slot-1 OVA, Chinese bracketed special & fractional forms.
        let sp = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【SP】【幕后】【1080P】.mkv", maxYear: 2027)
        #expect(sp.title == "星环战记" && sp.season == 0 && sp.episode == nil && sp.specialTag == "SP" && sp.episodeTitle == "幕后" && sp.kind == .special)

        let ovaNum = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【OVA01】【星之梦境】【1080P】.mkv", maxYear: 2027)
        #expect(ovaNum.season == 0 && ovaNum.episode == 1 && ovaNum.specialTag == "OVA" && ovaNum.episodeTitle == "星之梦境" && ovaNum.kind == .special)

        let ovaSpaced = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【OVA 02】【1080P】.mkv", maxYear: 2027)
        #expect(ovaSpaced.season == 0 && ovaSpaced.episode == 2 && ovaSpaced.specialTag == "OVA" && ovaSpaced.kind == .special)

        let slot1OVA = MediaTitleParser.parse(path: "动漫/（2006）星环战记/【OVA】【星之梦境】【1080P】.mkv", maxYear: 2027)
        #expect(slot1OVA.title == "星环战记" && slot1OVA.season == 0 && slot1OVA.specialTag == "OVA" && slot1OVA.episodeTitle == "星之梦境" && slot1OVA.kind == .special)

        let bracketSEFrac = MediaTitleParser.parse(path: "动漫/（2006）星环战记/【S01E08.5】【面具 の 轨迹】【1080P】.mkv", maxYear: 2027)
        #expect(bracketSEFrac.title == "星环战记" && bracketSEFrac.season == 0 && bracketSEFrac.episode == nil && bracketSEFrac.fractionalEpisode == "8.5" && bracketSEFrac.episodeTitle == "面具 の 轨迹" && bracketSEFrac.kind == .special)

        let bracketEFrac = MediaTitleParser.parse(path: "动漫/（2006）星环战记/【S01】【E08.5】【面具 の 轨迹】【1080P】.mkv", maxYear: 2027)
        #expect(bracketEFrac.fractionalEpisode == "8.5" && bracketEFrac.season == 0 && bracketEFrac.episode == nil && bracketEFrac.kind == .special)

        let bracketCNFrac = MediaTitleParser.parse(path: "动漫/（2006）星环战记/【S01】【第8.5话】【面具 の 轨迹】【1080P】.mkv", maxYear: 2027)
        #expect(bracketCNFrac.fractionalEpisode == "8.5" && bracketCNFrac.season == 0 && bracketCNFrac.episode == nil && bracketCNFrac.kind == .special)

        let bracketRecap = MediaTitleParser.parse(path: "动漫/（2006）星环战记/S01/【S01】【总集篇】【回忆录】【1080P】.mkv", maxYear: 2027)
        #expect(bracketRecap.season == 0 && bracketRecap.specialTag == "总集篇" && bracketRecap.episodeTitle == "回忆录" && bracketRecap.kind == .special)

        // Non-bracketed parity.
        let s01eFrac = MediaTitleParser.parse(path: "Show S01E08.5 Recap.mkv", maxYear: 2027)
        #expect(s01eFrac.title == "Show" && s01eFrac.season == 0 && s01eFrac.episode == nil && s01eFrac.fractionalEpisode == "8.5" && s01eFrac.episodeTitle == "Recap" && s01eFrac.kind == .special)

        let dashFrac = MediaTitleParser.parse(path: "Show - 12.5 [1080p].mkv", maxYear: 2027)
        #expect(dashFrac.title == "Show" && dashFrac.season == 0 && dashFrac.episode == nil && dashFrac.fractionalEpisode == "12.5" && dashFrac.kind == .special)

        let epFrac = MediaTitleParser.parse(path: "Show EP08.5.mkv", maxYear: 2027)
        #expect(epFrac.title == "Show" && epFrac.season == 0 && epFrac.episode == nil && epFrac.fractionalEpisode == "8.5" && epFrac.kind == .special)

        let cnFrac = MediaTitleParser.parse(path: "星环战记 第17.5话.mkv", maxYear: 2027)
        #expect(cnFrac.title == "星环战记" && cnFrac.season == 0 && cnFrac.episode == nil && cnFrac.fractionalEpisode == "17.5" && cnFrac.kind == .special)

        let bareFrac = MediaTitleParser.parse(path: "Show/S01/08.5.mkv", maxYear: 2027)
        #expect(bareFrac.title == "Show" && bareFrac.season == 0 && bareFrac.episode == nil && bareFrac.fractionalEpisode == "8.5" && bareFrac.kind == .special)

        let ovaTitled = MediaTitleParser.parse(path: "Show OVA - 星之梦境 [1080p].mkv", maxYear: 2027)
        #expect(ovaTitled.title == "Show" && ovaTitled.season == 0 && ovaTitled.episode == nil && ovaTitled.specialTag == "OVA" && ovaTitled.episodeTitle == "星之梦境" && ovaTitled.kind == .special)
    }

    @Test func fractionalAndSpecialBoundaryAndNegativeCases() {
        // Canonicalization and two-digit fractions.
        let p875 = MediaTitleParser.parse(path: "Show/S01/【S01】【8.75】【泳池】【1080P】.mkv", maxYear: 2027)
        #expect(p875.fractionalEpisode == "8.75" && p875.episode == nil && p875.season == 0 && p875.kind == .special)

        let p825 = MediaTitleParser.parse(path: "Show/S01/【S01】【8.25】【前传】【1080P】.mkv", maxYear: 2027)
        #expect(p825.fractionalEpisode == "8.25" && p825.episode == nil && p825.season == 0 && p825.kind == .special)

        let p0850 = MediaTitleParser.parse(path: "Show/S01/【S01】【08.50】【1080P】.mkv", maxYear: 2027)
        #expect(p0850.fractionalEpisode == "8.5" && p0850.episode == nil && p0850.season == 0 && p0850.kind == .special)

        let p05 = MediaTitleParser.parse(path: "Show/S01/【S01】【0.5】【序章】【1080P】.mkv", maxYear: 2027)
        #expect(p05.fractionalEpisode == "0.5" && p05.episode == nil && p05.season == 0 && p05.kind == .special)

        // Bare stems in a season folder accept only `.5`; dates, aspect ratios, frame rates, and other bare decimals stay ordinary files.
        let bare125 = MediaTitleParser.parse(path: "Show/S01/12.5.mkv", maxYear: 2027)
        #expect(bare125.fractionalEpisode == "12.5" && bare125.season == 0 && bare125.kind == .special)
        for ordinaryInSeason in ["Show/S01/03.15.mkv", "Show/S01/12.25.mkv", "Show/S01/1.2.mkv"] {
            let parsed = MediaTitleParser.parse(path: ordinaryInSeason, maxYear: 2027)
            #expect(parsed.fractionalEpisode == nil && parsed.season == 1 && parsed.kind == .episode, "\(ordinaryInSeason) must stay an ordinary season-1 file")
        }
        let aspectBracket = MediaTitleParser.parse(path: "[Group] Silent Harbor [1.85].mkv", maxYear: 2027)
        #expect(aspectBracket.title == "Silent Harbor" && aspectBracket.fractionalEpisode == nil && aspectBracket.season == nil && aspectBracket.episode == nil && aspectBracket.kind == .movie)
        let aspectGeneric = MediaTitleParser.parse(path: "[Group] Film [1.85].mkv", maxYear: 2027)
        #expect(aspectGeneric.fractionalEpisode == nil && aspectGeneric.season == nil && aspectGeneric.episode == nil && aspectGeneric.kind != .special)
        for fpsName in ["Show - 29.97.mkv", "Show - 59.94.mkv", "Show/S01/【S01】【29.97】【1080P】.mkv", "Show/S01/【S01】【59.94】【1080P】.mkv", "Show 29.97.mkv", "Show 59.94.mkv"] {
            let parsed = MediaTitleParser.parse(path: fpsName, maxYear: 2027)
            #expect(parsed.fractionalEpisode == nil, "\(fpsName) must not become a fractional episode")
        }

        // Audio channels (.0 and 5.1) never produce fractionalEpisode.
        for name in [
            "Silent.Harbor.2014.1080p.WEB-DL.DDP5.1.H264.mkv",
            "Silent.Harbor.2014.1080p.AAC2.0.mkv",
            "Show/S01/【S01】【01】【AAC 5.1】.mkv",
            "Show/S01/【S01】【01】【AAC 2.0】.mkv",
            "Show/Season 1/【5.1】【HEVC】.mkv",
            "Show/S01/【S01】【08.0】【1080P】.mkv",
            "Show.S01E08.5.1.AAC.mkv",
            "Movie - 5.1 [1080p].mkv",
        ] {
            let parsed = MediaTitleParser.parse(path: name, maxYear: 2027)
            #expect(parsed.fractionalEpisode == nil, "\(name) must not parse as fractionalEpisode")
        }
        // S01E08.5.1.AAC must keep episode 8 (not steal 5 from 5.1 audio).
        let ep8Audio = MediaTitleParser.parse(path: "Show.S01E08.5.1.AAC.mkv", maxYear: 2027)
        #expect(ep8Audio.season == 1 && ep8Audio.episode == 8 && ep8Audio.fractionalEpisode == nil)

        // Non-fractional dotted tokens stay split / untouched.
        let p14 = MediaTitleParser.parse(path: "Show.14.720p.mkv", maxYear: 2027)
        #expect(p14.fractionalEpisode == nil && p14.title == "Show 14")
        let p404 = MediaTitleParser.parse(path: "404.2019.720p.mkv", maxYear: 2027)
        #expect(p404.fractionalEpisode == nil && p404.title == "404" && p404.year == 2019)
        let pFps = MediaTitleParser.parse(path: "Show.12.50fps.mkv", maxYear: 2027)
        #expect(pFps.fractionalEpisode == nil)
        let pVer = MediaTitleParser.parse(path: "Show 1.2.3.mkv", maxYear: 2027)
        #expect(pVer.fractionalEpisode == nil)

        // `[S01E05] Night Shift.mkv` does not drop the series title as trailing episode text.
        let bracketedPrefixTitle = MediaTitleParser.parse(path: "[S01E05] Night Shift.mkv", maxYear: 2027)
        #expect(bracketedPrefixTitle.title == "Night Shift" && bracketedPrefixTitle.episodeTitle == nil)

        // `[SP][Some Show][01][1080p].mkv` still parses as fansub release group + show + ep 1.
        let spGroup = MediaTitleParser.parse(path: "[SP][Some Show][01][1080p].mkv", maxYear: 2027)
        #expect(spGroup.title == "Some Show" && spGroup.episode == 1 && spGroup.kind == .episode && spGroup.specialTag == nil)

        // `isSeasonEpisodeOrTechnicalBracketGroup` stays unchanged.
        #expect(MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup("S01"))
        #expect(MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup("E01"))
        #expect(MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup("HEVC 3840×2160P FLAC"))
        #expect(!MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup("08.5"))
        #expect(!MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup("OVA"))
        #expect(!MediaTitleParser.isSeasonEpisodeOrTechnicalBracketGroup("星之梦境"))
    }

    @Test func dashAndBracketFractionsRequireHalfQuarterOrSeriesContext() {
        // Without series context, arbitrary single-digit fractions on dash or bracket slots do not become specials.
        for nonSpecial in [
            "Movie - 1.2.mkv",
            "Title - 2.4.mkv",
            "Movie - 1.2 [1080p].mkv",
            "[Group] Movie [1.2].mkv",
            "[Group] Title [2.4][1080p].mkv",
        ] {
            let parsed = MediaTitleParser.parse(path: nonSpecial, maxYear: 2027)
            #expect(parsed.fractionalEpisode == nil && parsed.kind != .special, "\(nonSpecial) must not become a fractional special")
        }

        // Half and quarter fractions (.5, .25, .75) still work without explicit series context.
        for (name, expectedFrac) in [
            ("Show - 12.5 [1080p].mkv", "12.5"),
            ("Show - 8.25 [1080p].mkv", "8.25"),
            ("Show - 8.75 [1080p].mkv", "8.75"),
            ("[Group] Show [12.5][1080p].mkv", "12.5"),
            ("[Group] Show [8.25][1080p].mkv", "8.25"),
        ] {
            let parsed = MediaTitleParser.parse(path: name, maxYear: 2027)
            #expect(parsed.title == "Show" && parsed.season == 0 && parsed.fractionalEpisode == expectedFrac && parsed.kind == .special,
                    "\(name) should parse as fractional special \(expectedFrac)")
        }

        // With series context (season folder, season marker, or episode word), other single-digit fractions work.
        let inSeasonFolder = MediaTitleParser.parse(path: "Show/S01/Show - 2.4.mkv", maxYear: 2027)
        #expect(inSeasonFolder.title == "Show" && inSeasonFolder.season == 0 && inSeasonFolder.fractionalEpisode == "2.4" && inSeasonFolder.kind == .special)

        let bracketInSeasonFolder = MediaTitleParser.parse(path: "Show/S01/[Group] Show [1.2].mkv", maxYear: 2027)
        #expect(bracketInSeasonFolder.title == "Show" && bracketInSeasonFolder.season == 0 && bracketInSeasonFolder.fractionalEpisode == "1.2" && bracketInSeasonFolder.kind == .special)

        let withSeasonMarker = MediaTitleParser.parse(path: "Show S01 - 2.4.mkv", maxYear: 2027)
        #expect(withSeasonMarker.title == "Show" && withSeasonMarker.season == 0 && withSeasonMarker.fractionalEpisode == "2.4" && withSeasonMarker.kind == .special)

        let withEpisodeWord = MediaTitleParser.parse(path: "Show Episode 2.4.mkv", maxYear: 2027)
        #expect(withEpisodeWord.title == "Show" && withEpisodeWord.season == 0 && withEpisodeWord.fractionalEpisode == "2.4" && withEpisodeWord.kind == .special)
    }

    /// Pins parser output for standard "good" layouts and plain local folders against 0.6.1 (`1169f64`) expectations (D1 constraint, S8).
    @Test func goodLayoutRegressionPinBeforeContextChanges() {
        struct Case {
            let path: String
            let title: String
            let year: Int?
            let season: Int?
            let episode: Int?
            let kind: MediaTitleKind
            let key: String
        }
        let cases: [Case] = [
            Case(path: "Show (2011)/Season 1/Show S01E01.mkv", title: "Show", year: 2011, season: 1, episode: 1, kind: .episode, key: "show|2011"),
            Case(path: "/Volumes/Media/TV/Show (2011)/Season 1/Show S01E01.mkv", title: "Show", year: 2011, season: 1, episode: 1, kind: .episode, key: "show|2011"),
            Case(path: "/Volumes/Media/TV/Show/Season 1/Show S01E01.mkv", title: "Show", year: nil, season: 1, episode: 1, kind: .episode, key: "show"),
            Case(path: "/Volumes/Media/TV/Show/Season 1/01.mkv", title: "Show", year: nil, season: 1, episode: 1, kind: .episode, key: "show"),
            Case(path: "Show/Season 1/01.mkv", title: "Show", year: nil, season: 1, episode: 1, kind: .episode, key: "show"),
            Case(path: "Show (2011)/Show - 01.mkv", title: "Show", year: 2011, season: nil, episode: 1, kind: .episode, key: "show|2011"),
            // D1.3 + D1.5: opaque `01.mkv` inside a dated titled folder takes the folder title (`1169f64` produced `"01"`).
            Case(path: "Show (2011)/01.mkv", title: "Show", year: 2011, season: nil, episode: nil, kind: .movie, key: "show|2011"),
            Case(path: "Show/Specials/01.mkv", title: "Show", year: nil, season: 0, episode: 1, kind: .special, key: "show"),
            Case(path: "Show/Specials/Show S00E01.mkv", title: "Show", year: nil, season: 0, episode: 1, kind: .special, key: "show"),
            Case(path: "TV/Show/Season 1/Show S01E02.mkv", title: "Show", year: nil, season: 1, episode: 2, kind: .episode, key: "show"),
            Case(path: "TV/Show/Season 02/E05.mkv", title: "Show", year: nil, season: 2, episode: 5, kind: .episode, key: "show"),
            Case(path: "Movies/Film (2014)/Film.mkv", title: "Film", year: 2014, season: nil, episode: nil, kind: .movie, key: "film|2014"),
            Case(path: "Downloads/Show/Season 1/E01.mkv", title: "Show", year: nil, season: 1, episode: 1, kind: .episode, key: "show"),
            Case(path: "[Group] Show - 01 [1080p].mkv", title: "Show", year: nil, season: nil, episode: 1, kind: .episode, key: "show"),
            Case(path: "/Volumes/Shelf/动漫/（2011）时轨之门/S01/【S01】【01】【开端】【HEVC 3840×2160 FLAC】.mkv", title: "时轨之门", year: 2011, season: 1, episode: 1, kind: .episode, key: "时轨之门|2011"),
        ]
        for c in cases {
            let parsed = c.path.hasPrefix("/")
                ? MediaTitleParser.parse(url: URL(fileURLWithPath: c.path), maxYear: 2027)
                : MediaTitleParser.parse(path: c.path, maxYear: 2027)
            #expect(parsed.title == c.title, "\(c.path): title \(parsed.title)")
            #expect(parsed.year == c.year, "\(c.path): year \(String(describing: parsed.year))")
            #expect(parsed.season == c.season, "\(c.path): season \(String(describing: parsed.season))")
            #expect(parsed.episode == c.episode, "\(c.path): episode \(String(describing: parsed.episode))")
            #expect(parsed.kind == c.kind, "\(c.path): kind \(parsed.kind)")
            #expect(parsed.titleKey == c.key, "\(c.path): key \(parsed.titleKey)")
        }

        // Local home-folder paths (using the current user's isolated home directory).
        let home = FileManager.default.homeDirectoryForCurrentUser
        let homeFilm = MediaTitleParser.parse(url: home.appendingPathComponent("Movies/Film (2014)/Film.mkv"), maxYear: 2027)
        #expect(homeFilm.title == "Film" && homeFilm.year == 2014 && homeFilm.kind == .movie && homeFilm.titleKey == "film|2014")
        let homeDownloadShow = MediaTitleParser.parse(url: home.appendingPathComponent("Downloads/Show/Season 1/E01.mkv"), maxYear: 2027)
        #expect(homeDownloadShow.title == "Show" && homeDownloadShow.season == 1 && homeDownloadShow.episode == 1 && homeDownloadShow.kind == .episode && homeDownloadShow.titleKey == "show")
        let homeBareDownload = MediaTitleParser.parse(url: home.appendingPathComponent("Downloads/01.mkv"), maxYear: 2027)
        #expect(homeBareDownload.title == "01" && homeBareDownload.kind == .movie)

        // S8: `show` stays in genericContainerFolderNames so a multi-show `Show/` folder cannot become an unverified series root.
        #expect(SeriesFilmRules.isGenericContainerFolderName("Show"))
        #expect(SeriesFilmRules.candidateSeasonParentRoot(forEpisodeURL: URL(fileURLWithPath: "/private/fixture/Show/Season 1/Show S01E01.mkv")) == nil)

        // S1: audio files keep the exact 0.6.1 (1169f64) output (bare episode + two-level parent logic; no 0.6.2 folder titling).
        for ext in ["mp3", "flac", "m4a", "aac", "wav", "ogg", "opus"] {
            let inSeason = MediaTitleParser.parse(path: "Show/Season 1/01.\(ext)", maxYear: 2027)
            #expect(inSeason.title == "Show" && inSeason.year == nil && inSeason.season == 1 && inSeason.episode == 1 && inSeason.kind == .episode && inSeason.titleKey == "show",
                    "Audio .\(ext) in Show/Season 1 must match 0.6.1 output")
            let inAlbum = MediaTitleParser.parse(path: "Soundtrack Album/01.\(ext)", maxYear: 2027)
            #expect(inAlbum.title == "01" && inAlbum.year == nil && inAlbum.season == nil && inAlbum.episode == nil && inAlbum.kind == .movie && inAlbum.titleKey == "01",
                    "Audio .\(ext) in Soundtrack Album must match 0.6.1 output")
            let inDated = MediaTitleParser.parse(path: "Films/Silent Harbor (2014)/01.\(ext)", maxYear: 2027)
            #expect(inDated.title == "01" && inDated.year == nil && inDated.season == nil && inDated.episode == nil && inDated.kind == .movie && inDated.titleKey == "01",
                    "Audio .\(ext) in Films/Silent Harbor (2014) must match 0.6.1 output")
            let inUnit = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/雾港的回声/01.\(ext)", maxYear: 2027)
            #expect(inUnit.title == "01" && inUnit.year == nil && inUnit.season == nil && inUnit.episode == nil && inUnit.kind == .movie && inUnit.titleKey == "01",
                    "Audio .\(ext) in unit subfolder must match 0.6.1 output")
        }
        // Extensions not in 0.6.1's `mediaExtensions` keep their exact 0.6.1 output (extension not stripped, still never take 0.6.2 folder titling).
        for ext in ["ape", "wv", "alac"] {
            let inSeason = MediaTitleParser.parse(path: "Show/Season 1/01.\(ext)", maxYear: 2027)
            #expect(inSeason.title == "Show" && inSeason.year == nil && inSeason.season == 1 && inSeason.episode == nil && inSeason.episodeTitle == "01 \(ext)" && inSeason.kind == .episode && inSeason.titleKey == "show",
                    "Audio .\(ext) in Show/Season 1 must match 0.6.1 output")
            let inAlbum = MediaTitleParser.parse(path: "Soundtrack Album/01.\(ext)", maxYear: 2027)
            #expect(inAlbum.title == "01 \(ext)" && inAlbum.year == nil && inAlbum.season == nil && inAlbum.episode == nil && inAlbum.kind == .movie && inAlbum.titleKey == "01\(ext)",
                    "Audio .\(ext) in Soundtrack Album must match 0.6.1 output")
            let inDated = MediaTitleParser.parse(path: "Films/Silent Harbor (2014)/01.\(ext)", maxYear: 2027)
            #expect(inDated.title == "01 \(ext)" && inDated.year == nil && inDated.season == nil && inDated.episode == nil && inDated.kind == .movie && inDated.titleKey == "01\(ext)",
                    "Audio .\(ext) in Films/Silent Harbor (2014) must match 0.6.1 output")
            let inUnit = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/雾港的回声/01.\(ext)", maxYear: 2027)
            #expect(inUnit.title == "01 \(ext)" && inUnit.year == nil && inUnit.season == nil && inUnit.episode == nil && inUnit.kind == .movie && inUnit.titleKey == "01\(ext)",
                    "Audio .\(ext) in unit subfolder must match 0.6.1 output")
        }
    }

    /// N4: audio files route through a verbatim copy of the `1169f64` leaf & context parser so even bracketed
    /// track names and unit-subfolder tracks match 0.6.1 byte for byte.
    @Test func audioFilesKeepExact061OutputByteForByte() {
        // Leading numeric bracket inside non-season folder (`专辑/【01】【晨雾小调】.mp3`): 0.6.1 ignores `[01]` as
        // episode without a season parent, keeping `晨雾小调` as title (NOT taking `专辑` as series title!).
        let bracketedTrack = MediaTitleParser.parse(path: "专辑/【01】【晨雾小调】.mp3", maxYear: 2027)
        #expect(bracketedTrack.title == "晨雾小调")
        #expect(bracketedTrack.year == nil)
        #expect(bracketedTrack.season == nil)
        #expect(bracketedTrack.episode == nil)
        #expect(bracketedTrack.episodeTitle == nil)
        #expect(bracketedTrack.kind == .movie)
        #expect(bracketedTrack.titleKey == "晨雾小调")

        // Same bracketed shape under a weak unit folder (`动漫/（2011）时轨之门/ 0/【01】【零点的回响】.flac`):
        // audio keeps exact 0.6.1 output (`零点的回响`, movie) instead of 0.6.2's composite `时轨之门 0`.
        let unitBracketedAudio = MediaTitleParser.parse(path: "动漫/（2011）时轨之门/ 0/【01】【零点的回响】.flac", maxYear: 2027)
        #expect(unitBracketedAudio.title == "零点的回响")
        #expect(unitBracketedAudio.season == nil)
        #expect(unitBracketedAudio.episode == nil)
        #expect(unitBracketedAudio.kind == .movie)
        #expect(unitBracketedAudio.titleKey == "零点的回响")

        // Bracketed track with trailing audio codec tag (`夜航原声集/【02】【港湾微光】【FLAC】.flac`).
        let flacTrack = MediaTitleParser.parse(path: "夜航原声集/【02】【港湾微光】【FLAC】.flac", maxYear: 2027)
        #expect(flacTrack.title == "港湾微光")
        #expect(flacTrack.episode == nil)
        #expect(flacTrack.kind == .movie)
        #expect(flacTrack.titleKey == "港湾微光")

        // Bare track inside a dated album folder (`（2018）冬港交响/01.mp3`) stays `01` (movie), matching 0.6.1.
        let datedAlbum = MediaTitleParser.parse(path: "（2018）冬港交响/01.mp3", maxYear: 2027)
        #expect(datedAlbum.title == "01")
        #expect(datedAlbum.year == nil)
        #expect(datedAlbum.episode == nil)
        #expect(datedAlbum.kind == .movie)
        #expect(datedAlbum.titleKey == "01")

        // File URL overload routes directly to verbatim 0.6.1 without 0.6.2 parent sanitization/folder titling.
        let viaURL = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Music/专辑/【01】【晨雾小调】.mp3"), maxYear: 2027)
        #expect(viaURL.title == "晨雾小调" && viaURL.episode == nil && viaURL.kind == .movie && viaURL.titleKey == "晨雾小调")
    }
}
