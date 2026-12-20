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

    /// A mounted volume/account is never a title, but an identically named directory inside the
    /// library must not discard its child. All paths are synthetic; no share or mount is opened.
    @Test(arguments: ["Users", "Volumes"])
    func filesystemRootIsStrippedOnlyAtTheLocalRoot(_ label: String) throws {
        let children = ["Night Shift (2015)", "Season 02"]
        let leaf = "07.mkv"
        let parents = [label] + children
        let relative = (parents + [leaf]).joined(separator: "/")
        let reference = MediaTitleParser.parse(path: (children + [leaf]).joined(separator: "/"))
        #expect(reference.title == "Night Shift" && reference.year == 2015 && reference.season == 2 && reference.episode == 7)

        #expect(MediaTitleParser.parse(name: leaf, parents: parents) == reference)
        #expect(MediaTitleParser.parse(path: relative) == reference)
        let remote = try #require(URL(string: "https://catalog.invalid")).appendingPathComponent(relative)
        #expect(MediaTitleParser.parse(url: remote) == reference)

        for localRoot in [["Volumes", "FixtureMount"], ["Users", "FixtureAccount"], ["private", "fixture", "mount"]] {
            let local = "/" + (localRoot + parents + [leaf]).joined(separator: "/")
            #expect(MediaTitleParser.parse(path: local) == reference, "path under \(localRoot)")
            #expect(MediaTitleParser.parse(url: URL(fileURLWithPath: local)) == reference, "file URL under \(localRoot)")
        }

        // A dated account/volume is still not a movie title. Non-root generic folders remain
        // boundaries: information from *above* them cannot become a media title.
        let loose = MediaTitleParser.parse(path: leaf)
        for base in [[], ["System", "Volumes", "Data"]] {
            let labels = base + [label, "Fixture (2015)"]
            let absolute = "/" + (labels + [leaf]).joined(separator: "/")
            #expect(MediaTitleParser.parse(path: absolute) == loose)
            #expect(MediaTitleParser.parse(url: URL(fileURLWithPath: absolute)) == loose)
            #expect(MediaTitleParser.parse(name: leaf, parents: ["/"] + labels) == loose)
        }
        #expect(MediaTitleParser.parse(path: "Night Shift (2015)/" + label + "/" + leaf) == loose)
    }

    @Test(arguments: ["Users", "Volumes"])
    func specialOriginSeasonIgnoresTheMountNameButKeepsAnIdenticalRemoteSeason(_ label: String) throws {
        let components = [label, "Season 03", "OVA 01.mkv"]
        let local = URL(fileURLWithPath: "/" + components.joined(separator: "/"))
        let server = try #require(URL(string: "https://catalog.invalid"))
        let remote = components.reduce(server) { $0.appendingPathComponent($1) }
        #expect(MediaTitleParser.specialOriginSeason(of: local) == nil)
        #expect(MediaTitleParser.specialOriginSeason(of: remote) == 3)
    }

    @Test func rootAwareVideoHandlingDoesNotChangeTheFrozenAudioParser() {
        for ext in ["mp3", "flac", "m4a", "aac", "wav", "ogg", "opus", "ape", "wv", "alac"] {
            let leaf = "07." + ext
            for parents in [["/", "Season 02"], ["Users", "Night Shift (2015)", "Season 02"]] {
                #expect(MediaTitleParser.parse(name: leaf, parents: parents) ==
                        MediaTitleParserAudio061.parse(name: leaf, parents: Array(parents.suffix(2))))
            }
            let path = ["Volumes", "Night Shift (2015)", "Season 02", leaf].joined(separator: "/")
            #expect(MediaTitleParser.parse(path: path) == MediaTitleParserAudio061.parse(path: path))
            let file = URL(fileURLWithPath: "/" + path)
            #expect(MediaTitleParser.parse(url: file) == MediaTitleParserAudio061.parse(url: file))
        }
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

    private struct ParserSeededRNG: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        }

        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func parserTestSeed(defaultSeed: UInt64) -> UInt64 {
        if let raw = ProcessInfo.processInfo.environment["FLAYER_PARSER_TEST_SEED"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            if raw.hasPrefix("0x") || raw.hasPrefix("0X"), let parsed = UInt64(raw.dropFirst(2), radix: 16) {
                return parsed
            }
            if let parsed = UInt64(raw) {
                return parsed
            }
        }
        return defaultSeed
    }

    @Test func hostileNamesNeitherCrashNorStall() {
        let seed = Self.parserTestSeed(defaultSeed: 0x5EED_0701_2026_0001)
        let started = ContinuousClock.now
        let samples = [
            String(repeating: "(", count: 100_000),
            String(repeating: "[a ", count: 20_000),
            String(repeating: "第", count: 50_000),
            String(repeating: "S01E01", count: 10_000),
            "", "/", "////", ".mkv", ".", "-", "（）【】",
            String(repeating: "x.", count: 100_000),
            "S01E" + String(repeating: "1", count: 80) + "x.mkv",
            "S01E" + String(repeating: "1", count: 80) + "x.flac",
            "01｜“" + String(repeating: "“”\"", count: 200) + ".mkv",
            "01|" + String(repeating: "「」『』《》‘’", count: 100) + ".mkv",
            "第01集 " + String(repeating: "晴空 ", count: 200) + "第一季 01 归航.mp4",
        ]
        for sample in samples {
            _ = MediaTitleParser.parse(path: sample)
            _ = MediaTitleParser.parse(path: sample + "/")
        }
        var generator = ParserSeededRNG(seed: seed)
        let alphabet = Array("abc XYZ 0123456789０１２.-_[](){}|｜“”\"‘’「」『』《》第集季S E p x/\u{3000}！：1080pS01E02")
        for _ in 0..<2000 {
            let length = Int.random(in: 0..<60, using: &generator)
            let text = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
            _ = MediaTitleParser.parse(path: text)
        }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(5), "seed=\(seed) hostile names took \(elapsed)")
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

        // BE1: quoted-ordinal and leading-第NN集 video rules never apply to audio files (frozen 0.6.1 path).
        let quotedFlac = MediaTitleParser.parse(path: "Downloads/01 ｜“晴空物语”.flac", maxYear: 2027)
        #expect(quotedFlac.title == "01 |“晴空物语”")
        #expect(quotedFlac.listOrdinal == nil && quotedFlac.episode == nil && quotedFlac.season == nil && quotedFlac.part == nil && quotedFlac.kind == .movie)

        let quotedMp3 = MediaTitleParser.parse(path: "02 |\"雾港的回声\".mp3", maxYear: 2027)
        #expect(quotedMp3.title == "02 |\"雾港的回声\"")
        #expect(quotedMp3.listOrdinal == nil && quotedMp3.episode == nil && quotedMp3.kind == .movie)

        let leadingChineseAudio = MediaTitleParser.parse(path: "第01集 星环战记 第一季 01 那些年的放学时间.flac", maxYear: 2027)
        #expect(leadingChineseAudio.title.isEmpty && leadingChineseAudio.season == 1 && leadingChineseAudio.episode == 1 && leadingChineseAudio.episodeTitle == nil)
    }

    // MARK: BE1 — Quoted list ordinal, leading 第NN集…第N季 NN, regex stall, and seeded property tests

    @Test func quotedListOrdinalShapeInPlainAndTitledFolders() {
        struct PlainCase {
            let path: String
            let title: String
            let year: Int?
            let listOrdinal: Int
            let ids: [String: String]
            init(_ path: String, title: String, year: Int? = nil, listOrdinal: Int, ids: [String: String] = [:]) {
                self.path = path; self.title = title; self.year = year; self.listOrdinal = listOrdinal; self.ids = ids
            }
        }

        let plainCases: [PlainCase] = [
            // Every quote pair (all 6) and both bars (`｜` U+FF5C and ASCII `|`), 1–3 digits, ASCII & full-width, spacing variants.
            PlainCase("01 ｜“晴空物语”.mkv", title: "晴空物语", listOrdinal: 1),
            PlainCase("Downloads/01｜“晴空物语”.mkv", title: "晴空物语", listOrdinal: 1),
            PlainCase("Downloads/02 |\"雾港的回声\" 1995 1080p.mkv", title: "雾港的回声", year: 1995, listOrdinal: 2),
            PlainCase("Videos/０２｜\"雾港的回声\".mkv", title: "雾港的回声", listOrdinal: 2),
            PlainCase("Movies/3｜「灯塔的约定」.mp4", title: "灯塔的约定", listOrdinal: 3),
            PlainCase("04|‘时轨之门’.mkv", title: "时轨之门", listOrdinal: 4),
            PlainCase("Downloads/05 ｜ 『星环战记』.mkv", title: "星环战记", listOrdinal: 5),
            PlainCase("Downloads/006 |《归航》.mkv", title: "归航", listOrdinal: 6),
            PlainCase("１２３ | “Sky Tale”.mkv", title: "Sky Tale", listOrdinal: 123),
            PlainCase("Downloads/9｜“Harbor Echo”.mkv", title: "Harbor Echo", listOrdinal: 9),
            PlainCase("999|\"灯塔的约定\".mkv", title: "灯塔的约定", listOrdinal: 999),
            // Trailing years, glued tags, provider IDs, and lone apostrophe in tail.
            PlainCase("Downloads/02｜“雾港的回声”（1995）.mkv", title: "雾港的回声", year: 1995, listOrdinal: 2),
            PlainCase("03|\"灯塔的约定\"1080p.mkv", title: "灯塔的约定", listOrdinal: 3),
            PlainCase("Downloads/04｜“晴空物语”(2009) [tmdbid=12345] WEB-DL.mkv", title: "晴空物语", year: 2009, listOrdinal: 4, ids: ["tmdb": "12345"]),
            PlainCase("05｜“归航” (2013) Director’s Cut.mkv", title: "归航", year: 2013, listOrdinal: 5),
            // Films folder (Case B) keeps film title & listOrdinal (never collapses to episode).
            PlainCase("动漫/（2012）星环战记/剧场版/02 |\"雾港的回声\" 1995 1080p.mkv", title: "雾港的回声", year: 1995, listOrdinal: 2),
        ]

        for tc in plainCases {
            let parsed = MediaTitleParser.parse(path: tc.path, maxYear: 2027)
            #expect(parsed.title == tc.title, "\(tc.path): title got '\(parsed.title)' want '\(tc.title)'")
            #expect(parsed.year == tc.year, "\(tc.path): year got \(String(describing: parsed.year)) want \(String(describing: tc.year))")
            #expect(parsed.listOrdinal == tc.listOrdinal, "\(tc.path): listOrdinal got \(String(describing: parsed.listOrdinal)) want \(tc.listOrdinal)")
            #expect(parsed.season == nil, "\(tc.path): plain folder must not set season")
            #expect(parsed.episode == nil, "\(tc.path): plain folder must not set episode")
            #expect(parsed.part == nil, "\(tc.path): quoted ordinal must never set part")
            #expect(parsed.episodeTitle == nil, "\(tc.path): plain folder must not set episodeTitle")
            #expect(parsed.kind == .movie, "\(tc.path): plain folder must keep .movie kind, got \(parsed.kind)")
            #expect(parsed.providerIDs == tc.ids, "\(tc.path): ids got \(parsed.providerIDs) want \(tc.ids)")
            #expect(PreparedTitle.looksLikeATitle(parsed.title), "\(tc.path): cleaned title should be eligible for online matching")

            let urlParsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Drive/" + tc.path), maxYear: 2027)
            #expect(urlParsed == parsed, "\(tc.path): URL overload should match path overload")
        }

        struct TitledCase {
            let path: String
            let title: String
            let year: Int?
            let season: Int?
            let episode: Int
            let episodeTitle: String
            let kind: MediaTitleKind
            init(_ path: String, title: String, year: Int? = nil, season: Int? = nil, episode: Int, episodeTitle: String, kind: MediaTitleKind = .episode) {
                self.path = path; self.title = title; self.year = year; self.season = season
                self.episode = episode; self.episodeTitle = episodeTitle; self.kind = kind
            }
        }

        let titledCases: [TitledCase] = [
            // Case D: dated series folder, undated series folder, season-pack folder, and composite subfolder.
            TitledCase("动漫/（2009）晴空物语/01 ｜“归航”.mkv", title: "晴空物语", year: 2009, episode: 1, episodeTitle: "归航"),
            TitledCase("星环战记 (2012)/02 |\"雾港的回声\" 1995 1080p.mkv", title: "星环战记", year: 2012, episode: 2, episodeTitle: "雾港的回声"),
            TitledCase("星环战记/3｜「灯塔的约定」.mp4", title: "星环战记", episode: 3, episodeTitle: "灯塔的约定"),
            TitledCase("星环战记 S01/04|‘时轨之门’.mkv", title: "星环战记", season: 1, episode: 4, episodeTitle: "时轨之门"),
            TitledCase("动漫/（2012）星环战记/晴空物语/05｜『归航』.mkv", title: "星环战记 晴空物语", episode: 5, episodeTitle: "归航"),
            // Case A: season folder (English & Chinese), specials folder, and bare season folder.
            TitledCase("晴空物语 (2009)/Season 1/01 ｜“归航”.mkv", title: "晴空物语", year: 2009, season: 1, episode: 1, episodeTitle: "归航"),
            TitledCase("动漫/（2009）晴空物语/第一季/０２ |\"雾港的回声\" 1080p.mkv", title: "晴空物语", year: 2009, season: 1, episode: 2, episodeTitle: "雾港的回声"),
            TitledCase("星环战记/Specials/03｜「灯塔的约定」.mp4", title: "星环战记", season: 0, episode: 3, episodeTitle: "灯塔的约定", kind: .special),
            TitledCase("晴空物语 (2009)/Season 2/006 |《星环战记》 (1995) WEB-DL.mkv", title: "晴空物语", year: 2009, season: 2, episode: 6, episodeTitle: "星环战记"),
            TitledCase("Season 1/01｜“归航”.mkv", title: "", season: 1, episode: 1, episodeTitle: "归航"),
            // Case C: weak unit folder under dated series root.
            TitledCase("动漫/（2011）时轨之门/ 0/01 ｜“归航”.mkv", title: "时轨之门 0", episode: 1, episodeTitle: "归航"),
        ]

        for tc in titledCases {
            let parsed = MediaTitleParser.parse(path: tc.path, maxYear: 2027)
            #expect(parsed.title == tc.title, "\(tc.path): title got '\(parsed.title)' want '\(tc.title)'")
            #expect(parsed.year == tc.year, "\(tc.path): year got \(String(describing: parsed.year)) want \(String(describing: tc.year))")
            #expect(parsed.season == tc.season, "\(tc.path): season got \(String(describing: parsed.season)) want \(String(describing: tc.season))")
            #expect(parsed.episode == tc.episode, "\(tc.path): episode got \(String(describing: parsed.episode)) want \(tc.episode)")
            #expect(parsed.episodeTitle == tc.episodeTitle, "\(tc.path): episodeTitle got \(String(describing: parsed.episodeTitle)) want '\(tc.episodeTitle)'")
            #expect(parsed.listOrdinal == nil, "\(tc.path): titled/season folder must clear listOrdinal")
            #expect(parsed.part == nil, "\(tc.path): titled/season folder must keep part nil")
            #expect(parsed.kind == tc.kind, "\(tc.path): kind got \(parsed.kind) want \(tc.kind)")

            let urlParsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Drive/" + tc.path), maxYear: 2027)
            #expect(urlParsed == parsed, "\(tc.path): URL overload should match path overload")
        }
    }

    @Test func quotedListOrdinalNegativeAndEdgeCases() {
        struct RejectedCase {
            let name: String
            let plainTitle: String
            let titledTitle: String
            let titledYear: Int?
            init(_ name: String, plainTitle: String, titledTitle: String = "晴空物语", titledYear: Int? = 2009) {
                self.name = name
                self.plainTitle = plainTitle
                self.titledTitle = titledTitle
                self.titledYear = titledYear
            }
        }

        let rejectedCases: [RejectedCase] = [
            // 4-digit years / 4-digit numbers
            RejectedCase("2009 | \"晴空物语\".mkv", plainTitle: "2009 | \"晴空物语\"", titledTitle: "2009 | \"晴空物语\"", titledYear: nil),
            RejectedCase("2009｜“晴空物语”.mkv", plainTitle: "2009|“晴空物语”", titledTitle: "2009|“晴空物语”", titledYear: nil),
            RejectedCase("２００９｜“晴空物语”.mkv", plainTitle: "2009|“晴空物语”", titledTitle: "2009|“晴空物语”", titledYear: nil),
            RejectedCase("0001 | \"晴空物语\".mkv", plainTitle: "0001 | \"晴空物语\""),
            // Zero ordinals
            RejectedCase("0 | \"晴空物语\".mkv", plainTitle: "0 | \"晴空物语\"", titledTitle: "0 | \"晴空物语\"", titledYear: nil),
            RejectedCase("00｜“晴空物语”.mkv", plainTitle: "00|“晴空物语”"),
            RejectedCase("000｜「灯塔的约定」.mkv", plainTitle: "000| 灯塔的约定"),
            RejectedCase("００｜“晴空物语”.mkv", plainTitle: "00|“晴空物语”"),
            // Unclosed quotes
            RejectedCase("01｜“晴空物语.mkv", plainTitle: "01|“晴空物语"),
            RejectedCase("02 | \"雾港的回声.mkv", plainTitle: "02 | \"雾港的回声"),
            RejectedCase("03｜「灯塔的约定.mp4", plainTitle: "03| 灯塔的约定"),
            // Mismatched quotes
            RejectedCase("01｜“晴空物语\".mkv", plainTitle: "01|“晴空物语\""),
            RejectedCase("02｜「雾港的回声』.mkv", plainTitle: "02| 雾港的回声"),
            RejectedCase("03｜《灯塔的约定」.mkv", plainTitle: "03| 灯塔的约定"),
            RejectedCase("04｜‘归航\".mkv", plainTitle: "04|‘归航\""),
            // Empty or whitespace-only quotes
            RejectedCase("01｜“”.mkv", plainTitle: "01|“”"),
            RejectedCase("02 | \"   \".mkv", plainTitle: "02 | \" \""),
            RejectedCase("03｜「」.mkv", plainTitle: "03|"),
            RejectedCase("04｜《 》.mkv", plainTitle: "04|"),
            // Two quoted phrases or nested same-kind quotes
            RejectedCase("01｜\"晴空物语\" and \"归航\".mkv", plainTitle: "01|\"晴空物语\" and \"归航\""),
            RejectedCase("01｜“晴空物语” 与 “归航”.mkv", plainTitle: "01|“晴空物语” 与 “归航”"),
            RejectedCase("01｜“晴空物语” \"归航\".mkv", plainTitle: "01|“晴空物语” \"归航\""),
            RejectedCase("01｜“晴空“物语””.mkv", plainTitle: "01|“晴空“物语””"),
        ]

        for tc in rejectedCases {
            #expect(!MediaTitleParser.hasQuotedListOrdinal(tc.name), "\(tc.name) must not match quoted list ordinal")
            let parsed = MediaTitleParser.parse(path: "Downloads/" + tc.name, maxYear: 2027)
            #expect(parsed.title == tc.plainTitle, "\(tc.name) plain title got '\(parsed.title)' want '\(tc.plainTitle)'")
            #expect(parsed.listOrdinal == nil, "\(tc.name) must keep listOrdinal nil")
            #expect(parsed.episode == nil, "\(tc.name) must not become an episode")
            #expect(parsed.part == nil, "\(tc.name) must not set part")

            let inTitled = MediaTitleParser.parse(path: "晴空物语 (2009)/" + tc.name, maxYear: 2027)
            #expect(inTitled.title == tc.titledTitle, "晴空物语 (2009)/\(tc.name) title got '\(inTitled.title)' want '\(tc.titledTitle)'")
            #expect(inTitled.year == tc.titledYear, "晴空物语 (2009)/\(tc.name) year got \(String(describing: inTitled.year)) want \(String(describing: tc.titledYear))")
            #expect(inTitled.listOrdinal == nil, "晴空物语 (2009)/\(tc.name) must keep listOrdinal nil")
            #expect(inTitled.episode == nil, "晴空物语 (2009)/\(tc.name) must not become an episode")
            #expect(inTitled.episodeTitle == nil, "晴空物语 (2009)/\(tc.name) must keep episodeTitle nil")
            #expect(inTitled.part == nil, "晴空物语 (2009)/\(tc.name) must not set part")
        }

        // Files only: a folder named `01｜“晴空物语”` must never strip the prefix/quotes.
        let folderFromPath = MediaTitleParser.parse(path: "01｜“晴空物语”/", maxYear: 2027)
        let folderDirect = MediaTitleParser.parse(name: "01｜“晴空物语”", isFolder: true, maxYear: 2027)
        let folderSpaced = MediaTitleParser.parse(path: "01 ｜“晴空物语”/", maxYear: 2027)
        #expect(folderFromPath.listOrdinal == nil && folderFromPath.title == "01|“晴空物语”")
        #expect(folderDirect.listOrdinal == nil && folderDirect.title == "01|“晴空物语”")
        #expect(folderSpaced.listOrdinal == nil && folderSpaced.title == "01 |“晴空物语”")

        // Audio files stay on the frozen 061 path.
        #expect(!MediaTitleParser.hasQuotedListOrdinal("01 ｜“晴空物语”.flac"))
        #expect(!MediaTitleParser.hasQuotedListOrdinal("02 |\"雾港的回声\".mp3"))
    }

    @Test func quotedListOrdinalWithEpisodeTokensAndUnsplitTitlesInFolders() {
        // 1.1: Quoted-ordinal leaves carrying explicit episode tokens stay inside series/season folders,
        // preserve their explicit episode number, capture the quoted episodeTitle, and clear listOrdinal.
        let bracketEp = MediaTitleParser.parse(path: "晴空物语 (2009)/Season 1/01｜“开端” [01].mkv", maxYear: 2027)
        #expect(bracketEp.title == "晴空物语")
        #expect(bracketEp.year == 2009)
        #expect(bracketEp.season == 1)
        #expect(bracketEp.episode == 1)
        #expect(bracketEp.episodeTitle == "开端")
        #expect(bracketEp.listOrdinal == nil)
        #expect(bracketEp.part == nil)
        #expect(bracketEp.kind == .episode)

        let dashEp = MediaTitleParser.parse(path: "晴空物语 (2009)/01｜“终章 - 1”.mkv", maxYear: 2027)
        #expect(dashEp.title == "晴空物语")
        #expect(dashEp.year == 2009)
        #expect(dashEp.season == nil)
        #expect(dashEp.episode == 1)
        #expect(dashEp.episodeTitle == "终章")
        #expect(dashEp.listOrdinal == nil)
        #expect(dashEp.part == nil)
        #expect(dashEp.kind == .episode)

        let seInSeries = MediaTitleParser.parse(path: "晴空物语 (2009)/01｜“开端” S01E02.mkv", maxYear: 2027)
        #expect(seInSeries.title == "晴空物语")
        #expect(seInSeries.year == 2009)
        #expect(seInSeries.season == 1)
        #expect(seInSeries.episode == 2)
        #expect(seInSeries.episodeTitle == "开端")
        #expect(seInSeries.listOrdinal == nil)
        #expect(seInSeries.part == nil)
        #expect(seInSeries.kind == .episode)

        // Plain-folder leaf with explicit S01E02 keeps leaf title and nil listOrdinal.
        let seInPlain = MediaTitleParser.parse(path: "Downloads/01｜“开端” S01E02.mkv", maxYear: 2027)
        #expect(seInPlain.title == "开端")
        #expect(seInPlain.year == nil)
        #expect(seInPlain.season == 1)
        #expect(seInPlain.episode == 2)
        #expect(seInPlain.episodeTitle == nil)
        #expect(seInPlain.listOrdinal == nil)
        #expect(seInPlain.part == nil)
        #expect(seInPlain.kind == .episode)

        // Unusable quoted stem inside a series/season folder is not promoted into episodeTitle.
        let unusableQuoted = MediaTitleParser.parse(path: "晴空物语 (2009)/Season 1/01｜“video”.mkv", maxYear: 2027)
        #expect(unusableQuoted.title == "晴空物语" && unusableQuoted.year == 2009 && unusableQuoted.season == 1 && unusableQuoted.episode == 1)
        #expect(unusableQuoted.episodeTitle == nil && unusableQuoted.listOrdinal == nil && unusableQuoted.kind == .episode)

        // 1.2: Mixed-script, slash, and AKA episode titles survive intact in series/season folders.
        let mixedCjkLatin = MediaTitleParser.parse(path: "晴空物语/01｜“序章 Prologue”.mkv", maxYear: 2027)
        #expect(mixedCjkLatin.title == "晴空物语" && mixedCjkLatin.year == nil && mixedCjkLatin.season == nil && mixedCjkLatin.episode == 1)
        #expect(mixedCjkLatin.episodeTitle == "序章 Prologue" && mixedCjkLatin.alternateTitle == nil && mixedCjkLatin.listOrdinal == nil && mixedCjkLatin.kind == .episode)

        let mixedLatinCjk = MediaTitleParser.parse(path: "晴空物语/Season 1/01｜“Hello 世界”.mkv", maxYear: 2027)
        #expect(mixedLatinCjk.title == "晴空物语" && mixedLatinCjk.year == nil && mixedLatinCjk.season == 1 && mixedLatinCjk.episode == 1)
        #expect(mixedLatinCjk.episodeTitle == "Hello 世界" && mixedLatinCjk.alternateTitle == nil && mixedLatinCjk.listOrdinal == nil && mixedLatinCjk.kind == .episode)

        let fullWidthSlash = MediaTitleParser.parse(path: "晴空物语/01｜“光 ／ 影”.mkv", maxYear: 2027)
        #expect(fullWidthSlash.title == "晴空物语" && fullWidthSlash.episode == 1 && fullWidthSlash.episodeTitle == "光 / 影")
        #expect(fullWidthSlash.alternateTitle == nil && fullWidthSlash.listOrdinal == nil && fullWidthSlash.kind == .episode)

        let asciiSlash = MediaTitleParser.parse(name: "01｜“光 / 影”.mkv", parents: ["晴空物语"], maxYear: 2027)
        #expect(asciiSlash.title == "晴空物语" && asciiSlash.episode == 1 && asciiSlash.episodeTitle == "光 / 影")
        #expect(asciiSlash.alternateTitle == nil && asciiSlash.listOrdinal == nil && asciiSlash.kind == .episode)

        let akaEpTitle = MediaTitleParser.parse(path: "晴空物语/01｜“Harbor AKA Echo”.mkv", maxYear: 2027)
        #expect(akaEpTitle.title == "晴空物语" && akaEpTitle.episode == 1 && akaEpTitle.episodeTitle == "Harbor AKA Echo")
        #expect(akaEpTitle.alternateTitle == nil && akaEpTitle.listOrdinal == nil && akaEpTitle.kind == .episode)

        // Plain-folder dual-language quoted-ordinal file still splits title + alternateTitle.
        let plainDual = MediaTitleParser.parse(path: "Downloads/01｜“雾港的回声 Harbor Echo”.mkv", maxYear: 2027)
        #expect(plainDual.title == "雾港的回声" && plainDual.alternateTitle == "Harbor Echo" && plainDual.listOrdinal == 1)
        #expect(plainDual.episode == nil && plainDual.season == nil && plainDual.part == nil && plainDual.kind == .movie)

        // 1.5: Undated series/season folders do not inherit a quoted leaf's year.
        let undatedSeriesTailYear = MediaTitleParser.parse(path: "星环战记/02 |\"雾港的回声\" 1995 1080p.mkv", maxYear: 2027)
        #expect(undatedSeriesTailYear.title == "星环战记" && undatedSeriesTailYear.year == nil && undatedSeriesTailYear.titleKey == "星环战记")
        #expect(undatedSeriesTailYear.season == nil && undatedSeriesTailYear.episode == 2 && undatedSeriesTailYear.episodeTitle == "雾港的回声")
        #expect(undatedSeriesTailYear.listOrdinal == nil && undatedSeriesTailYear.kind == .episode)

        let undatedSeasonTailYear = MediaTitleParser.parse(path: "星环战记/Season 1/02 |\"雾港的回声\" 1995 1080p.mkv", maxYear: 2027)
        #expect(undatedSeasonTailYear.title == "星环战记" && undatedSeasonTailYear.year == nil && undatedSeasonTailYear.titleKey == "星环战记")
        #expect(undatedSeasonTailYear.season == 1 && undatedSeasonTailYear.episode == 2 && undatedSeasonTailYear.episodeTitle == "雾港的回声")
        #expect(undatedSeasonTailYear.listOrdinal == nil && undatedSeasonTailYear.kind == .episode)

        let undatedSeriesInnerYear = MediaTitleParser.parse(path: "星环战记/01｜“晴空物语 (1995)”.mkv", maxYear: 2027)
        #expect(undatedSeriesInnerYear.title == "星环战记" && undatedSeriesInnerYear.year == nil && undatedSeriesInnerYear.titleKey == "星环战记")
        #expect(undatedSeriesInnerYear.season == nil && undatedSeriesInnerYear.episode == 1 && undatedSeriesInnerYear.episodeTitle == "晴空物语")
        #expect(undatedSeriesInnerYear.listOrdinal == nil && undatedSeriesInnerYear.kind == .episode)
    }

    @Test func quotedListOrdinalCornerBracketTagsApostrophesAndCameraNames() {
        // 1.7(a): Technical CJK corner-bracket metadata tags in the tail are accepted and stripped.
        for path in [
            "Downloads/01｜“晴空物语” 「中文字幕」.mkv",
            "Downloads/01｜“晴空物语” 「中文字幕 1080p」.mkv",
            "Downloads/01｜“晴空物语” 『简日双语』.mkv",
            "Downloads/01｜“晴空物语” 『无字』.mkv",
        ] {
            let name = String(path.split(separator: "/").last!)
            #expect(MediaTitleParser.hasQuotedListOrdinal(name), "\(name) should match quoted list ordinal")
            let parsed = MediaTitleParser.parse(path: path, maxYear: 2027)
            #expect(parsed.title == "晴空物语", "\(path): title got '\(parsed.title)'")
            #expect(parsed.alternateTitle == nil, "\(path): unexpected alternateTitle \(String(describing: parsed.alternateTitle))")
            #expect(parsed.listOrdinal == 1 && parsed.episode == nil && parsed.season == nil && parsed.part == nil && parsed.kind == .movie, "\(path)")
        }

        // Non-tag corner-bracket / guillemet tails and same-kind bracket tails stay rejected.
        let rejectedTails: [(name: String, expectedTitle: String)] = [
            ("01｜“晴空物语” 「归航」.mkv", "01|“晴空物语” 归航"),
            ("01｜“晴空物语” 《归航》.mkv", "01|“晴空物语” 归航"),
            ("01｜「晴空物语」 「归航」.mkv", "01| 晴空物语 归航"),
        ]
        for tc in rejectedTails {
            #expect(!MediaTitleParser.hasQuotedListOrdinal(tc.name), "\(tc.name) must remain rejected")
            let parsed = MediaTitleParser.parse(path: "Downloads/" + tc.name, maxYear: 2027)
            #expect(parsed.title == tc.expectedTitle, "\(tc.name): title got '\(parsed.title)' want '\(tc.expectedTitle)'")
            #expect(parsed.listOrdinal == nil && parsed.episode == nil && parsed.part == nil, "\(tc.name)")
        }

        // 1.7(b): Intra-word typographic apostrophes (`’`) inside `‘…’` and in the tail (`Director’s Cut`) work,
        // while multi-quote and stray-quote forms stay rejected.
        let possessiveInner = MediaTitleParser.parse(path: "Downloads/01｜‘Harbor’s Echo’.mkv", maxYear: 2027)
        #expect(MediaTitleParser.hasQuotedListOrdinal("01｜‘Harbor’s Echo’.mkv"))
        #expect(possessiveInner.title == "Harbor’s Echo" && possessiveInner.listOrdinal == 1)
        #expect(possessiveInner.episode == nil && possessiveInner.season == nil && possessiveInner.part == nil && possessiveInner.kind == .movie)

        let possessiveTail = MediaTitleParser.parse(path: "Downloads/01｜‘Harbor Echo’ Director’s Cut.mkv", maxYear: 2027)
        #expect(MediaTitleParser.hasQuotedListOrdinal("01｜‘Harbor Echo’ Director’s Cut.mkv"))
        #expect(possessiveTail.title == "Harbor Echo" && possessiveTail.edition == "Director’s Cut" && possessiveTail.listOrdinal == 1)
        #expect(possessiveTail.episode == nil && possessiveTail.season == nil && possessiveTail.part == nil && possessiveTail.kind == .movie)

        let rejectedSingles: [(name: String, expectedTitle: String)] = [
            ("01｜‘晴空物语’ and ‘归航’.mkv", "01|‘晴空物语’ and ‘归航’"),
            ("01｜‘晴空物语’ and ’归航.mkv", "01|‘晴空物语’ and ’归航"),
        ]
        for tc in rejectedSingles {
            #expect(!MediaTitleParser.hasQuotedListOrdinal(tc.name), "\(tc.name) must remain rejected")
            let parsed = MediaTitleParser.parse(path: "Downloads/" + tc.name, maxYear: 2027)
            #expect(parsed.title == tc.expectedTitle, "\(tc.name): title got '\(parsed.title)' want '\(tc.expectedTitle)'")
            #expect(parsed.listOrdinal == nil && parsed.episode == nil && parsed.part == nil, "\(tc.name)")
        }

        // 1.9(a): Camera/device stems inside quoted-ordinal wrappers stay homeVideo and fail hasQuotedListOrdinal.
        #expect(!MediaTitleParser.hasQuotedListOrdinal("01 ｜“IMG_20240101”.mkv"))
        for path in [
            "Downloads/01 ｜“IMG_20240101”.mkv",
            "星环战记 (2012)/晴空物语/01 ｜“IMG_20240101”.mkv",
        ] {
            let parsed = MediaTitleParser.parse(path: path, maxYear: 2027)
            #expect(parsed.kind == .homeVideo && parsed.episode == nil && parsed.listOrdinal == nil, "\(path)")
        }
    }

    @Test func leadingChineseEpisodeSeasonTitleShape() {
        struct PositiveCase {
            let path: String
            let title: String
            let year: Int?
            let season: Int
            let episode: Int
            let episodeTitle: String?
            let kind: MediaTitleKind
            init(_ path: String, title: String, year: Int? = nil, season: Int, episode: Int, episodeTitle: String?, kind: MediaTitleKind = .episode) {
                self.path = path; self.title = title; self.year = year
                self.season = season; self.episode = episode; self.episodeTitle = episodeTitle; self.kind = kind
            }
        }

        let positiveCases: [PositiveCase] = [
            // Plain folder / bare file, Chinese & Arabic seasons, zero-padded & single-digit episode numbers.
            PositiveCase("Downloads/第01集 星环战记 第一季 01 那些年的放学时间.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "那些年的放学时间"),
            PositiveCase("第01集 星环战记 第一季 01 那些年的放学时间.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "那些年的放学时间"),
            PositiveCase("Downloads/第02集 晴空物语 第2季 02 雾港清晨.mkv",
                         title: "晴空物语", season: 2, episode: 2, episodeTitle: "雾港清晨"),
            PositiveCase("Downloads/第02集 晴空物语 第 2 季 02 雾港清晨.mkv",
                         title: "晴空物语", season: 2, episode: 2, episodeTitle: "雾港清晨"),
            PositiveCase("Downloads/第3集 灯塔的约定 第一季 03 归航.mp4",
                         title: "灯塔的约定", season: 1, episode: 3, episodeTitle: "归航"),
            PositiveCase("Downloads/第03集 灯塔的约定 第1季 3 归航.mp4",
                         title: "灯塔的约定", season: 1, episode: 3, episodeTitle: "归航"),
            PositiveCase("Downloads/第三集 时轨之门 第十二季 03 序幕.mp4",
                         title: "时轨之门", season: 12, episode: 3, episodeTitle: "序幕"),
            PositiveCase("Downloads/第01集 星环战记 第一季 01 那些年的放学时间 1080p.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "那些年的放学时间"),
            PositiveCase("Downloads/第04集 Sky Tale 第2季 04 Harbor Echo.mkv",
                         title: "Sky Tale", season: 2, episode: 4, episodeTitle: "Harbor Echo"),
            PositiveCase("Downloads/第01集 星环战记 第一季 01.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: nil),
            // Middle-title years, weak/strong tags before 第N季 (1.6), season 0 specials, full-width digits,
            // and attached repeat delimiters (1.8).
            PositiveCase("Downloads/第01集 星环战记 (2012) 第一季 01 开端.mp4",
                         title: "星环战记", year: 2012, season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 2012 第一季 01 开端.mp4",
                         title: "星环战记", year: 2012, season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 HDR 1080p 第一季 01 开端.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 2012 HDR 1080p 第一季 01 开端.mp4",
                         title: "星环战记", year: 2012, season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 第0季 01 序幕.mp4",
                         title: "星环战记", season: 0, episode: 1, episodeTitle: "序幕", kind: .special),
            PositiveCase("Downloads/第01集 星环战记 第零季 01 序幕.mp4",
                         title: "星环战记", season: 0, episode: 1, episodeTitle: "序幕", kind: .special),
            PositiveCase("Downloads/第０１集 星环战记 第一季 01 开端.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 第一季 01-开端.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 第一季 01：开端.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("Downloads/第01集 星环战记 第一季 01-1080p.mp4",
                         title: "星环战记", season: 1, episode: 1, episodeTitle: nil),
            // Inside a titled / series / season / different-title / conflicting-season folder.
            PositiveCase("星环战记 (2012)/第01集 星环战记 第一季 01 那些年的放学时间.mp4",
                         title: "星环战记", year: 2012, season: 1, episode: 1, episodeTitle: "那些年的放学时间"),
            PositiveCase("星环战记 (2012)/Season 1/第01集 星环战记 第一季 01 那些年的放学时间.mp4",
                         title: "星环战记", year: 2012, season: 1, episode: 1, episodeTitle: "那些年的放学时间"),
            PositiveCase("动漫/（2009）晴空物语/第二季/第05集 晴空物语 第2季 05 灯塔的约定.mkv",
                         title: "晴空物语", year: 2009, season: 2, episode: 5, episodeTitle: "灯塔的约定"),
            PositiveCase("晴空物语 (2009)/第01集 星环战记 第一季 01 开端.mp4",
                         title: "星环战记", year: nil, season: 1, episode: 1, episodeTitle: "开端"),
            PositiveCase("星环战记 (2012)/Season 2/第01集 星环战记 第一季 01 开端.mp4",
                         title: "星环战记", year: 2012, season: 1, episode: 1, episodeTitle: "开端"),
        ]

        for tc in positiveCases {
            let parsed = MediaTitleParser.parse(path: tc.path, maxYear: 2027)
            #expect(parsed.title == tc.title, "\(tc.path): title got '\(parsed.title)' want '\(tc.title)'")
            #expect(parsed.year == tc.year, "\(tc.path): year got \(String(describing: parsed.year)) want \(String(describing: tc.year))")
            #expect(parsed.season == tc.season, "\(tc.path): season got \(String(describing: parsed.season)) want \(tc.season)")
            #expect(parsed.episode == tc.episode, "\(tc.path): episode got \(String(describing: parsed.episode)) want \(tc.episode)")
            #expect(parsed.episodeTitle == tc.episodeTitle, "\(tc.path): episodeTitle got \(String(describing: parsed.episodeTitle)) want \(String(describing: tc.episodeTitle))")
            #expect(parsed.alternateTitle == nil, "\(tc.path): subtitle must go to episodeTitle, never alternateTitle")
            #expect(parsed.kind == tc.kind, "\(tc.path): kind got \(parsed.kind) want \(tc.kind)")

            let urlParsed = MediaTitleParser.parse(url: URL(fileURLWithPath: "/Volumes/Drive/" + tc.path), maxYear: 2027)
            #expect(urlParsed == parsed, "\(tc.path): URL overload should match path overload")
        }

        // Negative cases: missing 第N季, missing repeated NN, mismatched repeated NN, conflicting markers in middle span (1.6),
        // multi-episode leading/repeated ranges (1.8 / 4.2), empty middle title, and folder form.
        let missingSeason = MediaTitleParser.parse(path: "Downloads/第01集 星环战记 01 那些年的放学时间.mp4", maxYear: 2027)
        #expect(missingSeason.title.isEmpty && missingSeason.season == nil && missingSeason.episode == 1 && missingSeason.episodeTitle == nil)

        let missingRepeatBare = MediaTitleParser.parse(path: "Downloads/第01集 开端 第一季.mp4", maxYear: 2027)
        #expect(missingRepeatBare.title.isEmpty && missingRepeatBare.season == 1 && missingRepeatBare.episode == 1 && missingRepeatBare.episodeTitle == nil)

        let missingRepeatInSeries = MediaTitleParser.parse(path: "星环战记/Season 1/第01集 开端 第一季.mp4", maxYear: 2027)
        #expect(missingRepeatInSeries.title == "星环战记" && missingRepeatInSeries.season == 1 && missingRepeatInSeries.episode == 1 && missingRepeatInSeries.episodeTitle == nil)

        let mismatchedRepeat = MediaTitleParser.parse(path: "Downloads/第01集 星环战记 第一季 02 那些年的放学时间.mp4", maxYear: 2027)
        #expect(mismatchedRepeat.title.isEmpty && mismatchedRepeat.season == 1 && mismatchedRepeat.episode == 1 && mismatchedRepeat.episodeTitle == nil)

        let personalInBareSeason = MediaTitleParser.parse(path: "Season 1/第01集 小明的生日.mp4", maxYear: 2027)
        #expect(personalInBareSeason.title.isEmpty && personalInBareSeason.season == 1 && personalInBareSeason.episode == 1 && personalInBareSeason.episodeTitle == nil)

        // 1.6: Conflicting markers between `第NN集` and `第N季` must reject Shape 2.
        for conflictingPath in [
            "Downloads/第01集 星环战记 - 05 第一季 01 开端.mp4",
            "Downloads/第01集 时轨之门 - 0 第一季 01 开端.mp4",
            "Downloads/第01集 星环战记 S02 第一季 01 开端.mp4",
            "Downloads/第01集 星环战记 Part 2 第一季 01 开端.mp4",
        ] {
            let parsed = MediaTitleParser.parse(path: conflictingPath, maxYear: 2027)
            #expect(parsed.title.isEmpty && parsed.episodeTitle == nil, "\(conflictingPath): must reject Shape 2")
        }

        // 1.8: Repeated episode range (`01-02`) must not be misread as a single episode + subtitle.
        let repeatRange = MediaTitleParser.parse(path: "Downloads/第01集 星环战记 第一季 01-02 开端.mp4", maxYear: 2027)
        #expect(repeatRange.title.isEmpty && repeatRange.season == 1 && repeatRange.episode == 1 && repeatRange.episodeTitle == nil)

        // 4.2: Multi-episode leading `第01-02集` and empty middle title stay rejected.
        let leadingMultiEp = MediaTitleParser.parse(path: "Downloads/第01-02集 星环战记 第一季 01 开端.mp4", maxYear: 2027)
        #expect(leadingMultiEp.title.isEmpty && leadingMultiEp.season == 1 && leadingMultiEp.episode == 1 && leadingMultiEp.episodeEnd == 2 && leadingMultiEp.episodeTitle == nil)

        let emptyMiddleTitle = MediaTitleParser.parse(path: "Downloads/第01集 第一季 01 开端.mp4", maxYear: 2027)
        #expect(emptyMiddleTitle.title.isEmpty && emptyMiddleTitle.season == 1 && emptyMiddleTitle.episode == 1 && emptyMiddleTitle.episodeTitle == nil)

        let folderShape = MediaTitleParser.parse(path: "第01集 星环战记 第一季 01 那些年的放学时间/", maxYear: 2027)
        #expect(folderShape.title.isEmpty)
        #expect(folderShape.season == 1 && folderShape.episode == 1 && folderShape.episodeTitle == nil)
    }

    @Test func unchangedBehaviorGuardsForBE1() {
        // 1. `01 Title.mkv` keeps today's exact output (quotes + bar are required), while bare `01.mkv` in a series/season folder is episode 1.
        let leadingNumPlain = MediaTitleParser.parse(path: "Downloads/01 Title.mkv", maxYear: 2027)
        #expect(leadingNumPlain.title == "01 Title" && leadingNumPlain.season == nil && leadingNumPlain.episode == nil && leadingNumPlain.listOrdinal == nil && leadingNumPlain.kind == .movie)
        #expect(!PreparedTitle.looksLikeATitle(leadingNumPlain.title))

        let leadingNumDatedSeries = MediaTitleParser.parse(path: "晴空物语 (2009)/01 Title.mkv", maxYear: 2027)
        #expect(leadingNumDatedSeries.title == "晴空物语" && leadingNumDatedSeries.year == 2009 && leadingNumDatedSeries.season == nil && leadingNumDatedSeries.episode == nil && leadingNumDatedSeries.listOrdinal == nil && leadingNumDatedSeries.kind == .movie)

        let leadingNumSeason = MediaTitleParser.parse(path: "晴空物语/Season 1/01 Title.mkv", maxYear: 2027)
        #expect(leadingNumSeason.title == "晴空物语" && leadingNumSeason.season == 1 && leadingNumSeason.episode == nil && leadingNumSeason.episodeTitle == "01 Title" && leadingNumSeason.listOrdinal == nil && leadingNumSeason.kind == .episode)

        let bareEpisodeInSeason = MediaTitleParser.parse(path: "晴空物语/Season 1/01.mkv", maxYear: 2027)
        #expect(bareEpisodeInSeason.title == "晴空物语" && bareEpisodeInSeason.season == 1 && bareEpisodeInSeason.episode == 1 && bareEpisodeInSeason.listOrdinal == nil && bareEpisodeInSeason.kind == .episode)

        let bareEpisodeInSeriesPack = MediaTitleParser.parse(path: "晴空物语 S01/01.mkv", maxYear: 2027)
        #expect(bareEpisodeInSeriesPack.title == "晴空物语" && bareEpisodeInSeriesPack.season == 1 && bareEpisodeInSeriesPack.episode == 1 && bareEpisodeInSeriesPack.listOrdinal == nil && bareEpisodeInSeriesPack.kind == .episode)

        // 2. `01 | Intro.mp4` and `01 ｜ Intro.mp4` (bar without quotes) keep today's exact result and stay ineligible for online lookup.
        for path in ["01 | Intro.mp4", "Downloads/01 | Intro.mp4", "01 ｜ Intro.mp4", "Downloads/01 ｜ Intro.mp4"] {
            let parsed = MediaTitleParser.parse(path: path, maxYear: 2027)
            #expect(parsed.title == "01 | Intro", "\(path): got '\(parsed.title)'")
            #expect(parsed.season == nil && parsed.episode == nil && parsed.part == nil && parsed.listOrdinal == nil && parsed.kind == .movie)
            #expect(!PreparedTitle.looksLikeATitle(parsed.title))
        }

        let barInDatedSeries = MediaTitleParser.parse(path: "晴空物语 (2009)/01 | Intro.mp4", maxYear: 2027)
        #expect(barInDatedSeries.title == "晴空物语" && barInDatedSeries.year == 2009 && barInDatedSeries.season == nil && barInDatedSeries.episode == nil && barInDatedSeries.listOrdinal == nil && barInDatedSeries.kind == .movie)

        let barInSeason = MediaTitleParser.parse(path: "晴空物语/Season 1/01 | Intro.mp4", maxYear: 2027)
        #expect(barInSeason.title == "晴空物语" && barInSeason.season == 1 && barInSeason.episode == nil && barInSeason.episodeTitle == "01 | Intro" && barInSeason.listOrdinal == nil && barInSeason.kind == .episode)

        // 3. A quoted phrase without a leading ordinal and bar keeps today's exact result (plain, series, and season folders).
        let curlyQuoted = MediaTitleParser.parse(path: "“晴空物语”.mkv", maxYear: 2027)
        #expect(curlyQuoted.title == "“晴空物语”" && curlyQuoted.listOrdinal == nil && curlyQuoted.episode == nil && curlyQuoted.kind == .movie)

        let curlyQuotedInSeries = MediaTitleParser.parse(path: "晴空物语 (2009)/“晴空物语”.mkv", maxYear: 2027)
        #expect(curlyQuotedInSeries.title == "“晴空物语”" && curlyQuotedInSeries.year == 2009 && curlyQuotedInSeries.season == nil && curlyQuotedInSeries.episode == nil && curlyQuotedInSeries.listOrdinal == nil && curlyQuotedInSeries.kind == .movie)

        let curlyQuotedInSeason = MediaTitleParser.parse(path: "晴空物语/Season 1/“晴空物语”.mkv", maxYear: 2027)
        #expect(curlyQuotedInSeason.title == "晴空物语" && curlyQuotedInSeason.season == 1 && curlyQuotedInSeason.episode == nil && curlyQuotedInSeason.episodeTitle == "“晴空物语”" && curlyQuotedInSeason.listOrdinal == nil && curlyQuotedInSeason.kind == .episode)

        let asciiQuoted = MediaTitleParser.parse(path: "\"雾港的回声\".mkv", maxYear: 2027)
        #expect(asciiQuoted.title == "\"雾港的回声\"" && asciiQuoted.listOrdinal == nil && asciiQuoted.episode == nil && asciiQuoted.kind == .movie)

        let embeddedQuoted = MediaTitleParser.parse(path: "星环战记 “归航”.mkv", maxYear: 2027)
        #expect(embeddedQuoted.title == "星环战记 “归航”" && embeddedQuoted.listOrdinal == nil && embeddedQuoted.episode == nil && embeddedQuoted.kind == .movie)

        // 4. `第03集 Title.mkv` in a series/season folder keeps today's exact result.
        let cnEpDatedSeries = MediaTitleParser.parse(path: "星环战记 (2012)/第03集 归航.mkv", maxYear: 2027)
        #expect(cnEpDatedSeries.title == "星环战记" && cnEpDatedSeries.year == 2012 && cnEpDatedSeries.season == nil && cnEpDatedSeries.episode == 3 && cnEpDatedSeries.episodeTitle == nil && cnEpDatedSeries.kind == .episode)

        let cnEpSeasonFolder = MediaTitleParser.parse(path: "星环战记/Season 1/第03集 归航.mkv", maxYear: 2027)
        #expect(cnEpSeasonFolder.title == "星环战记" && cnEpSeasonFolder.season == 1 && cnEpSeasonFolder.episode == 3 && cnEpSeasonFolder.episodeTitle == nil && cnEpSeasonFolder.kind == .episode)
    }

    @Test func seasonEpisodeRegexDoesNotStallAndPreservesMultiEpisodeParsing() {
        // Adversarial backtracking inputs for both video (`MediaTitleParser`) and audio (`MediaTitleParserAudio061`).
        let started = ContinuousClock.now
        for digitsCount in [40, 60, 80] {
            let digits = String(repeating: "1", count: digitsCount)
            for ext in ["mkv", "flac"] {
                let adversarial = "S01E\(digits)x.\(ext)"
                let parsed = MediaTitleParser.parse(path: adversarial, maxYear: 2027)
                #expect(parsed.season == nil && parsed.episode == nil, "\(adversarial) must not parse as an episode")
            }
        }
        for repCount in [20, 40, 60] {
            let repeatedDash = String(repeating: "-1", count: repCount)
            let repeatedE = String(repeating: "e01", count: repCount)
            for ext in ["mkv", "flac"] {
                for stem in ["S01E01\(repeatedDash)x", "S01E01\(repeatedE)x"] {
                    let adversarial = "\(stem).\(ext)"
                    let parsed = MediaTitleParser.parse(path: adversarial, maxYear: 2027)
                    #expect(parsed.season == nil && parsed.episode == nil, "\(adversarial) must not parse as an episode")
                }
            }
        }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(1), "seasonEpisodeRegex stall check took \(elapsed)")

        // Valid multi-episode forms keep identical results on both video and audio paths.
        let validCases: [(stem: String, season: Int, episode: Int, episodeEnd: Int)] = [
            ("Night Shift S01E01-E02", 1, 1, 2),
            ("Night Shift S01E01E02", 1, 1, 2),
            ("Night Shift S01E01-02-03", 1, 1, 3),
            ("Night Shift S01E05E06E07", 1, 5, 7),
        ]
        for tc in validCases {
            for ext in ["mkv", "flac"] {
                let parsed = MediaTitleParser.parse(path: "\(tc.stem).\(ext)", maxYear: 2027)
                #expect(parsed.title == "Night Shift", "\(tc.stem).\(ext): title got '\(parsed.title)'")
                #expect(parsed.season == tc.season && parsed.episode == tc.episode && parsed.episodeEnd == tc.episodeEnd && parsed.kind == .episode,
                        "\(tc.stem).\(ext): got S\(String(describing: parsed.season))E\(String(describing: parsed.episode))-\(String(describing: parsed.episodeEnd)) \(parsed.kind)")
            }
        }

        // Audio061 single-episode, multi-episode, and 4-digit episode coverage.
        let audioSingle = MediaTitleParser.parse(path: "S01E01.flac", maxYear: 2027)
        #expect(audioSingle.title.isEmpty && audioSingle.season == 1 && audioSingle.episode == 1 && audioSingle.episodeEnd == nil && audioSingle.kind == .episode)

        let audioMulti = MediaTitleParser.parse(path: "S01E01-02.flac", maxYear: 2027)
        #expect(audioMulti.title.isEmpty && audioMulti.season == 1 && audioMulti.episode == 1 && audioMulti.episodeEnd == 2 && audioMulti.kind == .episode)

        let audioFourDigit = MediaTitleParser.parse(path: "S01E1001-1002.flac", maxYear: 2027)
        #expect(audioFourDigit.title.isEmpty && audioFourDigit.season == 1 && audioFourDigit.episode == 1001 && audioFourDigit.episodeEnd == 1002 && audioFourDigit.kind == .episode)
    }

    @Test func quotedListOrdinalPropertyTestNeverBecomesEpisodeOrPart() {
        let seed = Self.parserTestSeed(defaultSeed: 0x5EED_0701_2026_0002)
        var rng = ParserSeededRNG(seed: seed)

        let bars = ["|", "｜"]
        let quotePairs: [(String, String)] = [
            ("“", "”"), ("\"", "\""), ("‘", "’"), ("「", "」"), ("『", "』"), ("《", "》"),
        ]
        let plainFolders = ["", "Downloads/", "Videos/", "Movies/"]
        let fullWidthDigits = Array("０１２３４５６７８９")
        let safeConsonants = Array("bcdfghklmnprstvz")
        let safeVowels = Array("aeiou")
        let safeCJK = Array("晴空物语时轨之门星环战记雾港回声灯塔约定归航海风林川月影晨光山谷溪流")

        func randomLatinWord() -> String {
            while true {
                let syllableCount = Int.random(in: 2...3, using: &rng)
                var out = ""
                for s in 0..<syllableCount {
                    let c = safeConsonants.randomElement(using: &rng)!
                    let v = safeVowels.randomElement(using: &rng)!
                    out.append(s == 0 && Bool.random(using: &rng) ? Character(String(c).uppercased()) : c)
                    out.append(v)
                }
                let check = MediaTitleParser.parse(path: "Downloads/\(out).mkv", maxYear: 2027)
                if check.title == out && check.kind == .movie && check.season == nil && check.episode == nil && check.part == nil {
                    return out
                }
            }
        }

        func randomCJKWord() -> String {
            let length = Int.random(in: 2...5, using: &rng)
            return String((0..<length).map { _ in safeCJK.randomElement(using: &rng)! })
        }

        func formatOrdinal(_ value: Int) -> String {
            var ascii = String(value)
            let padWidth = Int.random(in: ascii.count...3, using: &rng)
            if ascii.count < padWidth {
                ascii = String(repeating: "0", count: padWidth - ascii.count) + ascii
            }
            let widthStyle = Int.random(in: 0...2, using: &rng)
            switch widthStyle {
            case 0:
                return ascii
            case 1:
                return String(ascii.map { ch in fullWidthDigits[Int(ch.asciiValue! - 48)] })
            default:
                return String(ascii.map { ch in
                    Bool.random(using: &rng) ? fullWidthDigits[Int(ch.asciiValue! - 48)] : ch
                })
            }
        }

        for iteration in 0..<600 {
            let ordinal: Int = {
                switch iteration % 3 {
                case 0: return Int.random(in: 1...9, using: &rng)
                case 1: return Int.random(in: 10...99, using: &rng)
                default: return Int.random(in: 100...999, using: &rng)
                }
            }()
            let ordinalText = formatOrdinal(ordinal)
            let bar = bars.randomElement(using: &rng)!
            let (openQuote, closeQuote) = quotePairs.randomElement(using: &rng)!
            let folder = plainFolders.randomElement(using: &rng)!
            let spBeforeBar = Bool.random(using: &rng) ? " " : ""
            let spAfterBar = Bool.random(using: &rng) ? " " : ""

            let style = iteration % 3
            let words: [String] = {
                let count = Int.random(in: 1...3, using: &rng)
                switch style {
                case 0:
                    return (0..<count).map { _ in randomLatinWord() }
                case 1:
                    return (0..<count).map { _ in randomCJKWord() }
                default:
                    return [randomCJKWord(), randomLatinWord()]
                }
            }()
            let inner = words.joined(separator: " ")
            let path = "\(folder)\(ordinalText)\(spBeforeBar)\(bar)\(spAfterBar)\(openQuote)\(inner)\(closeQuote).mkv"

            let parsed = MediaTitleParser.parse(path: path, maxYear: 2027)
            let baseline = MediaTitleParser.parse(path: "\(folder)\(inner).mkv", maxYear: 2027)
            let context = "seed=\(seed) iter=\(iteration) input=\(path)"

            #expect(!parsed.title.isEmpty, "\(context): empty title")
            #expect(parsed.title == baseline.title, "\(context): title got '\(parsed.title)' want '\(baseline.title)'")
            #expect(PreparedTitle.looksLikeATitle(parsed.title), "\(context): cleaned title '\(parsed.title)' must pass looksLikeATitle")
            if style != 2 {
                #expect(parsed.title == inner, "\(context): pure-script title got '\(parsed.title)' want '\(inner)'")
            } else {
                #expect(parsed.alternateTitle == baseline.alternateTitle, "\(context): alternateTitle got \(String(describing: parsed.alternateTitle)) want \(String(describing: baseline.alternateTitle))")
            }
            #expect(parsed.listOrdinal == ordinal, "\(context): listOrdinal got \(String(describing: parsed.listOrdinal)) want \(ordinal)")
            #expect(parsed.season == nil, "\(context): unexpected season \(String(describing: parsed.season))")
            #expect(parsed.episode == nil, "\(context): unexpected episode \(String(describing: parsed.episode))")
            #expect(parsed.part == nil, "\(context): unexpected part \(String(describing: parsed.part))")
            #expect(parsed.kind != .episode && parsed.kind == .movie, "\(context): unexpected kind \(parsed.kind)")
        }
    }

    // MARK: 0.7.0 parser follow-ups (review of the quoted-ordinal and 第NN集 … 第N季 NN work)

    /// Item 1: a folder whose parsed title is empty or only a year cannot adopt a quoted-ordinal file.
    @Test func quotedOrdinalNotAdoptedByYearOnlyFolder() {
        for path in [
            "2024/02｜“晴空物语”.mkv",
            "Downloads/2024/02｜“晴空物语”.mkv",
            "（2024）/02｜“晴空物语”.mkv",
            "Downloads/(2024)/02｜“晴空物语”.mkv",
        ] {
            let parsed = MediaTitleParser.parse(path: path, maxYear: 2027)
            #expect(parsed.title == "晴空物语", "\(path): title got '\(parsed.title)'")
            #expect(parsed.listOrdinal == 2, "\(path): listOrdinal got \(String(describing: parsed.listOrdinal))")
            #expect(parsed.episode == nil && parsed.season == nil && parsed.episodeTitle == nil && parsed.part == nil, "\(path)")
            #expect(parsed.kind == .movie, "\(path): kind \(parsed.kind)")
        }
        // A folder with a real title keeps today's behaviour: the folder title wins, the ordinal is the episode.
        let real = MediaTitleParser.parse(path: "星环战记/02｜“晴空物语”.mkv", maxYear: 2027)
        #expect(real.title == "星环战记" && real.episode == 2 && real.episodeTitle == "晴空物语" && real.listOrdinal == nil)
    }

    /// Item 2: `’` is an apostrophe only between Latin letters followed by a short suffix; otherwise it closes `‘…’`.
    @Test func rightSingleQuoteClosesAfterCJKOrGluedWord() {
        for (curly, single) in [
            ("08｜“灯塔的约定”第2集.mp4", "08｜‘灯塔的约定’第2集.mp4"),
            ("06｜“Sky Tale”Remastered.mp4", "06｜‘Sky Tale’Remastered.mp4"),
        ] {
            #expect(MediaTitleParser.hasQuotedListOrdinal(single), "\(single) must match")
            for dir in ["", "Downloads/"] {
                let a = MediaTitleParser.parse(path: dir + single, maxYear: 2027)
                let b = MediaTitleParser.parse(path: dir + curly, maxYear: 2027)
                #expect(a == b, "\(dir + single): got \(a) want \(b)")
                #expect(a.title == (single.contains("Sky") ? "Sky Tale" : "灯塔的约定"), "\(dir + single): title \(a.title)")
            }
        }
        let cjk = MediaTitleParser.parse(path: "08｜‘灯塔的约定’第2集.mp4", maxYear: 2027)
        #expect(cjk.title == "灯塔的约定" && cjk.episode == 2)  // the glued 第2集 is the episode, as with “ ”
        let latin = MediaTitleParser.parse(path: "06｜‘Sky Tale’Remastered.mp4", maxYear: 2027)
        #expect(latin.title == "Sky Tale" && latin.listOrdinal == 6 && latin.episode == nil)
        // Real apostrophes keep working; two quote pairs stay rejected.
        #expect(MediaTitleParser.hasQuotedListOrdinal("01｜‘Harbor’s Echo’.mkv"))
        #expect(MediaTitleParser.hasQuotedListOrdinal("01｜‘Harbor Echo’ Director’s Cut.mkv"))
        #expect(MediaTitleParser.hasQuotedListOrdinal("01｜‘Don’t Look’.mkv"))
        #expect(!MediaTitleParser.hasQuotedListOrdinal("01｜‘灯塔的约定’ and ‘归航’.mkv"))
        #expect(!MediaTitleParser.hasQuotedListOrdinal("01｜‘Sky Tale’Remastered ‘归航’.mkv"))
    }

    /// Item 3: a same-kind corner-bracket group in the tail is a tag when its interior is technical, otherwise a second phrase.
    @Test func cornerQuotedTitleAcceptsSameKindTechnicalTag() {
        for (name, title) in [
            ("03｜「灯塔的约定」「1080p」.mp4", "灯塔的约定"),
            ("03｜「灯塔的约定」 「中文字幕」.mp4", "灯塔的约定"),
            ("01｜「晴空物语」 「中文字幕」.mkv", "晴空物语"),
            ("04｜『星环战记』『简日双语』.mkv", "星环战记"),
            ("03｜「灯塔的约定」『1080p』.mp4", "灯塔的约定"),
        ] {
            #expect(MediaTitleParser.hasQuotedListOrdinal(name), "\(name) must match")
            let parsed = MediaTitleParser.parse(path: "Downloads/" + name, maxYear: 2027)
            #expect(parsed.title == title, "\(name): title got '\(parsed.title)'")
            #expect(parsed.alternateTitle == nil && parsed.listOrdinal != nil && parsed.episode == nil && parsed.kind == .movie, "\(name)")
        }
        for name in [
            "01｜「晴空物语」 「归航」.mkv",
            "01｜「晴空物语」「中文字幕」「归航」.mkv",
            "01｜「晴空物语」 「中文字幕.mkv",
            "01｜「晴空物语」 中文字幕」.mkv",
            "01｜『星环战记』 『归航』.mkv",
        ] {
            #expect(!MediaTitleParser.hasQuotedListOrdinal(name), "\(name) must stay rejected")
            let parsed = MediaTitleParser.parse(path: "Downloads/" + name, maxYear: 2027)
            #expect(parsed.listOrdinal == nil && parsed.episode == nil, "\(name)")
        }
    }

    /// Item 4: a bracket group before any title word in the `第NN集 … 第N季 NN` span is a release group, not the title.
    @Test func leadingChineseEpisodeSeasonSkipsReleaseGroupBeforeTitle() {
        for path in [
            "Downloads/第01集 [GRP] 星环战记 第1季 01 开端.mp4",
            "第01集 {GRP} 星环战记 第1季 01 开端.mp4",
        ] {
            let parsed = MediaTitleParser.parse(path: path, maxYear: 2027)
            #expect(parsed.title == "星环战记", "\(path): title got '\(parsed.title)'")
            #expect(parsed.alternateTitle == nil, "\(path): alternate \(String(describing: parsed.alternateTitle))")
            #expect(parsed.season == 1 && parsed.episode == 1 && parsed.episodeTitle == "开端" && parsed.kind == .episode, "\(path)")
            #expect(parsed.hasReleaseGroup, "\(path)")
        }
        // Without a group the result is unchanged.
        let plain = MediaTitleParser.parse(path: "Downloads/第01集 星环战记 第1季 01 开端.mp4", maxYear: 2027)
        #expect(plain.title == "星环战记" && plain.season == 1 && plain.episode == 1 && plain.episodeTitle == "开端" && !plain.hasReleaseGroup)
    }

    /// Item 5: a real part marker inside or after the quotes in the film-descriptor rule (pins current behaviour).
    @Test func quotedOrdinalFilmDescriptorPartMarkers() {
        let inside = MediaTitleParser.parse(path: "Movies/01｜“归航 Part 2”.mkv", maxYear: 2027)
        #expect(inside.title == "归航" && inside.part == 2 && inside.listOrdinal == 1 && inside.episode == nil && inside.kind == .movie, "inside: \(inside)")
        let after = MediaTitleParser.parse(path: "Movies/03｜“归航” Part 2.mkv", maxYear: 2027)
        #expect(after.title == "归航" && after.part == 2 && after.listOrdinal == 3 && after.episode == nil && after.kind == .movie, "after: \(after)")
    }
}
