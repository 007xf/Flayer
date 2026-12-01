import Foundation
import Testing
@testable import Flayer

let differentSidecarSeries: [(first: String, second: String, languageTag: String)] = [
    ("Show 2 - 01", "Show - 01", "chs"),
    ("Re Zero 2nd Season - 01", "Re Zero - 01", "chs"),
    ("Show II - 01", "Show - 01", "chs"),
    ("[Grp] Show - 01 [1080p]", "[Grp] Show 2 - 01 [1080p]", "chs"),
    ("Seitokai no Ichizon - 01", "Seitokai no Ichizon Lv.2 - 01", "chs"),
    ("[Grp][Some Show][01][1080P]", "[Grp][Some Show Zoku][01][1080P]", "sc"),
    ("Show - 01", "Show Plus - 01", "chs")
]

struct SidecarNameFixture: Sendable, CustomTestStringConvertible {
    enum MatchingDirection: Equatable, Sendable {
        case neither, both, secondToFirst
    }

    let id: String
    let first: String
    let second: String
    private let matchingDirection: MatchingDirection
    let otherVideoNames: [String]
    private let bothDirections: Bool

    init(_ id: String, _ first: String, _ second: String, matchingDirection: MatchingDirection = .neither,
         otherVideoNames: [String] = [], bothDirections: Bool = true) {
        self.id = id
        self.first = first
        self.second = second
        self.matchingDirection = matchingDirection
        self.otherVideoNames = otherVideoNames
        self.bothDirections = bothDirections
    }

    var testDescription: String { "\(id): \(first) / \(second)" }

    var directions: [(videoStem: String, subtitleStem: String, matches: Bool)] {
        let forward = (first, second, matchingDirection == .both)
        guard bothDirections else { return [forward] }
        return [forward, (second, first, matchingDirection != .neither)]
    }

    static let review: [SidecarNameFixture] = [
        .init("N01", "Show 3 - 05", "Show - 05"),
        .init("N02", "Show III - 05", "Show II - 05"),
        .init("N03", "Show Second Season - 05", "Show - 05"),
        .init("N04", "Show 第2期 - 05", "Show - 05"),
        .init("N05", "Show 二期 - 05", "Show - 05"),
        .init("N06", "Show 第二季 - 05", "Show 第一季 - 05"),
        .init("N07", "Show S2 - 05", "Show S02E05"),
        .init("N08", "Show The Movie - 01", "Show - 01"),
        .init("N09", "Show (2019) - 01", "Show - 01"),
        .init("N10", "Show (2019) S01E01", "Show S01E01"),
        .init("N11", "Show 2019 S01E01", "Show S01E01"),
        .init("N12", "Show (2019) - 01", "Show (2009) - 01"),
        .init("N13", "Show: Next - 01", "Show - 01"),
        .init("N14", "Show - Next - 01", "Show - 01"),
        .init("N15", "[GroupA] Show - 01 [1080p]", "[GroupB] Show - 01 [720p]"),
        .init("N16", "Ｓｈｏｗ - 01", "Show - 01"),
        .init("N17", "Cafe\u{301} - 01", "Café - 01", matchingDirection: .both),
        .init("N18", "Show - 01v2", "Show - 01"),
        .init("N19", "My Show - 01", "Show - 01"),
        .init("N20", "Show Me - 01", "Show - 01"),
        .init("N21", "The Show Returns - 01", "The Show - 01"),
        .init("N22", "Show.S01E02.1080p.WEB", "Show.S01E02.GroupB"),
        .init("N23", "Show - 01 (Season 2)", "Show - 01"),
        .init("N24", "Show - 01 [S2]", "Show - 01"),
        .init("N25", "[Grp][Show 2][01][1080P]", "[Grp][Show][01][1080P]"),
        .init("N26", "Show Zoku - 01", "Show - 01"),
        .init("N27", "Show Final Season - 01", "Show - 01"),
        .init("N28", "Show Part 2 - 01", "Show - 01"),
        .init("N29", "Shows - 01", "Show - 01"),
        .init("N30", "Show Lv2 - 01", "Show - 01"),
        .init("N31", "Show.S01E02.REPACK", "Show.S01E02"),
        .init("N32", "Show (TV) - 01", "Show (2019) - 01"),
        .init("N33", "某剧 第2季 第01集", "某剧 第01集"),
        .init("N34", "Show.S01E02.Season.2", "Show.S01E02"),
        .init("N35", "Show [Season 2] - 01", "Show - 01"),
        .init("N36", "Show (2nd Season) - 01", "Show - 01"),
        .init("N37", "Show - 01 - The Beginning", "Show - 01"),
        .init("N38", "Show - 01 Movie", "Show - 01"),
        .init("P01", "Some Show EP02", "[Grp][Some Show][02]"),
        .init("P02", "It.E02", "It.[02]"),
        .init("P03", "Some Show EP02", "Some Show 第02集"),
        .init("P04", "Show.S01E02.1080p.WEB-GrpA", "Show.S01E02.720p.WEB-GrpB"),
        .init("P05", "Show.S01E02.1080p.WEB", "Show.1x02"),
        .init("X1", "Show - 01", "Show - 01 [Season 2]", bothDirections: false),
        .init("X2", "Show - 01", "Show - 01 [第二季]", bothDirections: false),
        .init("X3", "Show - 01", "Show - 01 (2019)", bothDirections: false),
        .init("X4", "Show - 01", "Show - 01 [S02]", bothDirections: false),
        .init("X5", "Show - 01", "Show - 01 [S2][1080p]", otherVideoNames: ["Show - 02.mkv"], bothDirections: false),
        .init("X6", "Show (2019) - 01", "Show (2009) - 01", otherVideoNames: ["Show (2009) - 02.mkv"], bothDirections: false),
        .init("X7", "Show - 01", "Show [Season 2] - 01", otherVideoNames: ["Show [Season 2] - 01.mkv"], bothDirections: false),
        .init("X8", "Show - 01", "Show (Season 2) - 01", bothDirections: false)
    ]

    static let additional: [SidecarNameFixture] = [
        .init("E01", "Show - 01 [Season]", "Show - 01"),
        .init("E02", "Show - 01 [Part]", "Show - 01"),
        .init("E03", "Show - 01 [Cour]", "Show - 01"),
        .init("E04", "Show - 01 (Lv)", "Show - 01"),
        .init("E05", "Show - 01 [最終篇]", "Show - 01"),
        .init("E06", "Show - 01 [續篇]", "Show - 01"),
        .init("E07", "Show - 01 [続]", "Show - 01"),
        .init("E08", "Show - 01 [III]", "Show - 01"),
        .init("E09", "Show - 01 ［ＩＶ］", "Show - 01"),
        .init("E10", "Show - 01 (2nd)", "Show - 01"),
        .init("E11", "Show - 01 [第２期]", "Show - 01"),
        .init("E12", "Show - 01 [Season 2 WEB]", "Show - 01"),
        .init("E13", "Show - 01 (2024)", "Show - 01"),
        .init("E14", "[Season 2] Show - 01", "Show - 01"),
        .init("E15", "[2019] Show - 01", "Show - 01"),
        .init("E16", "Show (Blue Sky) - 01", "Show (Blue Sea) - 01"),
        .init("E17", "Show - 01 (Broadcast Cut) [1080p]", "Show - 01 (Streaming Cut) [720p]"),
        .init("E18", "Show - 01 [TV] [1080p]", "Show - 01 [720p]"),
        .init("E19", "Show - 01 劇場版", "Show - 01"),
        .init("E20", "Show - 01 Recap", "Show - 01"),
        .init("E21", "Show - 01.5 [720p]", "Show - 01 [1080p]"),
        .init("E22", "Show.E01.5.WEB", "Show.E01.BDRip"),
        .init("E23", "Show.E01v2.WEB", "Show.E01.BDRip"),
        .init("E24", "Show - 01-02 [720p]", "Show - 01 [1080p]"),
        .init("E25", "Show.S01E01-E02.WEB", "Show.S01E01.BDRip"),
        .init("E26", "Show River - 01", "Show Harbor - 01"),
        .init("E27", "Ｓｈｏｗ ［Ｓ０２］ - ０１", "Show - 01"),
        .init("E28", "Cafe\u{301} - 01", "Cafe - 01"),
        .init("E29", "Cafe\u{301} - 02 [720p]", "Café - 01 [1080p]"),
        .init("E30", "Show - 01 [Track2]", "Show - 01"),
        .init("E31", "Show - 01 (2)", "Show - 01"),
        .init("E32", "Show - 01 [Part 2]", "Show - 01"),
        .init("E33", "Show - 01 [Final]", "Show - 01"),
        .init("E34", "Show - 01 [Zoku]", "Show - 01"),
        .init("E35", "Show - 01 [後部]", "Show - 01"),
        .init("E36", "Show - 01 [X]", "Show - 01"),
        .init("E37", "Show - 01 (Blue Sky)", "Show - 01"),
        .init("E38", "Show - 01 [The Beginning]", "Show - 01"),
        .init("E39", "[Ember] Show - 01", "Show - 01"),
        .init("E40", "Show - 01 [Ember]", "Show - 01"),
        .init("T01", "Show - 01 [a1B2c3D4]", "Show - 01", matchingDirection: .secondToFirst),
        .init("T02", "Show - 01 [12345678]", "Show - 01", matchingDirection: .secondToFirst),
        .init("T03", "Show - 01 [H.265 HEVC-10bit WEB-DL FLAC 2.0 v2 chs&jp]", "Show - 01"),
        .init("T04", "Show (2019) - 01 [1080p]", "Show (2019) E01 [720p]"),
        .init("T05", "Show - 01 [Season 2] [1080p]", "Show E01 [Season 2] [720p]"),
        .init("T06", "Show [1080p BDRip HEVC-10bit FLAC] - 01", "Show E01 [720p]"),
        .init("T07", "[DBD-Raws] Show - 01", "[Blue-Team] Show E01"),
        .init("T08", "Show - 01 [H.265 HEVC-10bit WEB-DL FLAC 2.0 chs&jp]", "Show - 01", matchingDirection: .secondToFirst),
        .init("M01", "Show[1080P]", "Show", bothDirections: false),
        .init("M02", "Show[2019]", "Show", bothDirections: false),
        .init("M03", "Show[10bit]", "Show", bothDirections: false),
        .init("M04", "Show[ABCD1234]", "Show", bothDirections: false),
        .init("M05", "Show v2", "Show", bothDirections: false)
    ]
}

struct SubtitleLocatorTests {
    @Test func subtitleExtensionsAndStems() {
        let cases: [(name: String, fileExtension: String?, stem: String)] = [
            ("a.srt.txt", "srt", "a"),
            ("a.ASS.TXT", "ass", "a"),
            ("a.txt", nil, "a"),
            ("a.srt.bak", nil, "a.srt"),
            ("a.srt", "srt", "a")
        ]
        let directory = FileManager.default.temporaryDirectory
        for fixture in cases {
            let file = directory.appendingPathComponent(fixture.name)
            #expect(SubtitleLocator.subtitleExtension(of: file) == fixture.fileExtension, "\(fixture.name)")
            #expect(SubtitleLocator.stem(of: file) == fixture.stem, "\(fixture.name)")
        }
    }

    @Test(arguments: ["zh-Hans", "zh-Hant", "en"], ["Grp", "DBD-Raws"])
    func aSeasonOfDoubledSidecarsStaysWithItsOwnEpisodes(_ interfaceLanguage: String, _ releaseGroup: String) throws {
        let stems = (1...12).map { episode in
            "[\(releaseGroup)][Some Show][\(String(format: "%02d", episode))][1080P][BDRip][HEVC-10bit][FLAC]"
        }
        let files = stems.flatMap { ["\($0).mkv", "\($0).sc.srt.txt", "\($0).tc.srt.txt"] }
        try withFiles(files) { folder in
            let scripts = interfaceLanguage == "zh-Hant" ? ["tc", "sc"] : ["sc", "tc"]
            for stem in stems {
                let media = folder.appendingPathComponent("\(stem).mkv")
                let matches = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(), interfaceLanguage: interfaceLanguage)
                #expect(matches.map(\.lastPathComponent) == scripts.map { "\(stem).\($0).srt.txt" }, "\(stem)")
            }
        }
    }

    @Test func neighbourAndPartialNamesDoNotMatch() throws {
        let cases: [(media: String, subtitles: [String], matches: [String])] = [
            ("Show 1.mkv", ["Show 10.srt", "Show 11.srt"], []),
            ("Show 1.mkv", ["Show 1.srt", "Show 10.srt", "Show 1 2.srt"], ["Show 1.srt"]),
            ("Ep 2.mkv", ["Ep 20.srt", "Ep 2 (1).srt"], []),
            ("Show - 02.mkv", ["Show - 02v2.ass"], []),
            ("Show[01].mkv", ["Show[011].srt"], []),
            ("Show 1.mkv", ["A Show 1 Extra.srt", "Show 1 unknown.srt", "Show 1.txt"], [])
        ]
        for fixture in cases {
            try withFiles([fixture.media] + fixture.subtitles) { folder in
                let media = folder.appendingPathComponent(fixture.media)
                let matches = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(), interfaceLanguage: "en")
                #expect(matches.map(\.lastPathComponent) == fixture.matches, "\(fixture.media), \(fixture.subtitles)")
                #expect(SubtitleLocator.bestMatch(for: media)?.lastPathComponent == fixture.matches.first,
                        "\(fixture.media), \(fixture.subtitles)")
            }
        }
    }

    static let episodeMarkerPairs: [(videoStem: String, subtitle: String)] = [
        ("Show.S01E02.1080p.WEB", "Show.S01E02.GroupB.chs.ass"),
        ("Show.S01E02.1080p.WEB", "Show.S02E02.GroupB.chs.ass"),
        ("Show.S01E02.1080p.WEB", "Show.1x02.GroupB.chs.ass"),
        ("Show.S01E02.1080p.WEB", "Show.EP02.GroupB.chs.ass"),
        ("[Grp][Some Show][02][1080P]", "Some Show EP02.sc.ass"),
        ("Some Show EP02", "[Grp][Some Show][02].sc.ass"),
        ("Some Show EP02", "Some Show 第02集.tc.ass"),
        ("Some Show E02.WEB", "Some Show 第02集.tc.ass"),
        ("Some Show 第2话.WEB", "Some Show #02.en.ass"),
        ("Some Show - 02 [1080P]", "Some Show E02.en.ass"),
        ("Some Show E02.WEB", "Another Series E02.en.ass"),
        ("Show[1080P][2019][10bit][ABCD1234]", "Show[2019].chs.ass"),
        ("Show[ABCD1234]", "Show[1234].chs.ass"),
        ("Show v2.WEB", "Show[02].chs.ass"),
        ("Show OVA 01.WEB", "Show[01].chs.ass"),
        ("Show OVA 01.WEB", "Show OVA 01.chs.ass"),
        ("Show OVA 01.WEB", "Show OVA 02.chs.ass"),
        ("Show OVA 01.WEB", "Show SP 01.chs.ass"),
        ("Show.S01E02.WEB", "Show.S01E20.GroupB.chs.srt"),
        ("Show.S01E02.WEB", "Other.S01E02.GroupB.chs.srt")
    ]

    static let specialKinds = ["SP", "OVA", "NCOP", "NCED", "PV", "Menu"]

    static func differentlyNamedSpecialSubtitles(_ kind: String) -> [String] {
        ["Show \(kind) 01.en.srt", "Show \(kind) 02.en.srt", "Show[01].en.srt"]
    }

    @Test func episodeMarkersDoNotBridgeDifferentStems() throws {
        for (videoStem, subtitle) in Self.episodeMarkerPairs {
            let video = "\(videoStem).mkv"
            try withFiles([video, subtitle]) { folder in
                let media = folder.appendingPathComponent(video)
                let matches = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(), interfaceLanguage: "en")
                #expect(matches.isEmpty, "\(video), \(subtitle)")
            }
        }
    }

    @Test func partialSeriesNamesDoNotMatch() throws {
        for fixture in differentSidecarSeries {
            for (videoStem, subtitleStem) in [(fixture.first, fixture.second), (fixture.second, fixture.first)] {
                let video = "\(videoStem).mkv"
                let subtitle = "\(subtitleStem).\(fixture.languageTag).ass"
                try withFiles([video, subtitle]) { folder in
                    let media = folder.appendingPathComponent(video)
                    let matches = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh"], interfaceLanguage: "en")
                    #expect(matches.isEmpty, "\(video), \(subtitle)")
                }
            }
        }
    }

    @Test(arguments: SidecarNameFixture.review + SidecarNameFixture.additional)
    func localReviewCasesRequireTheVideoStemAndRecognizedTags(_ fixture: SidecarNameFixture) throws {
        for (videoStem, subtitleStem, shouldMatch) in fixture.directions {
            let video = "\(videoStem).mkv"
            let subtitle = "\(subtitleStem).chs.ass"
            let expected = shouldMatch ? [subtitle] : []
            try withFiles([video, subtitle] + fixture.otherVideoNames) { folder in
                let media = folder.appendingPathComponent(video)
                let matches = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh"], interfaceLanguage: "en")
                #expect(matches.map(\.url.lastPathComponent) == expected, "\(video) / \(subtitle)")
                let best = SubtitleLocator.bestMatch(for: media, preferredLanguage: "zh", interfaceLanguage: "en")
                #expect(best?.lastPathComponent == expected.first, "\(video) / \(subtitle)")
            }
        }
    }

    @Test func companionFolderKeepsEachSeasonsOwnSidecar() throws {
        let sidecars = ["Show - 01.chs.ass", "Show 2 - 01.chs.ass", "Show - 02.chs.ass", "Other - 01.chs.ass", "Show S2 - 01.chs.ass"]
        let fixtures = [
            ("Show - 01.mkv", "Show - 02.mkv", sidecars[0]),
            ("Show 2 - 01.mkv", "Show - 02.mkv", sidecars[1]),
            ("Show - 02.mkv", "Show - 01.mkv", sidecars[2])
        ]
        for (video, sibling, expected) in fixtures {
            try withFiles([video, sibling] + sidecars.map { "Subs/\($0)" }) { folder in
                let media = folder.appendingPathComponent(video)
                let matches = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh"], interfaceLanguage: "en")
                #expect(matches.map(\.url.lastPathComponent) == [expected], "\(video)")
            }
        }
        let videos = [fixtures[0].0, fixtures[1].0]
        try withFiles(videos + sidecars.prefix(2).map { "Subs/\($0)" }) { folder in
            for (video, expected) in zip(videos, sidecars) {
                let media = folder.appendingPathComponent(video)
                let matches = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh"], interfaceLanguage: "en")
                #expect(matches.map(\.url.lastPathComponent) == [expected], "\(video)")
            }
        }
    }

    @Test(arguments: SubtitleLocatorTests.specialKinds)
    func specialsAlsoRequireTheVideoStem(_ kind: String) throws {
        let video = "Show \(kind) 01.WEB.mkv"
        try withFiles([video] + Self.differentlyNamedSpecialSubtitles(kind)) { folder in
            let media = folder.appendingPathComponent(video)
            let matches = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(), interfaceLanguage: "en")
            #expect(matches.isEmpty)
        }
    }

    @Test func shortSeriesNamesRequireTheStemAndDoNotBecomeLanguageTags() throws {
        let files = ["It.E02.WEB.mkv", "It.[02].ass", "It.[02].chs.ass", "It.E02.WEB.chs.ass", "It.E02.WEB.ass"]
        try withFiles(files) { folder in
            let media = folder.appendingPathComponent(files[0])
            let ranked = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh"], interfaceLanguage: "en")
            #expect(ranked.map(\.url.lastPathComponent) == [files[3], files[4]])
            #expect(ranked.map(\.language) == ["zh", nil])
        }
    }

    @Test func companionSidecarsRequireTheirOwnVideoStem() throws {
        let files = ["Show.S01E02.1080p.WEB.mkv", "Show.S01E02.GroupB.mkv", "Subs/Show.S01E02.Release.sc.srt.txt",
                     "Subs/Show.S01E02.GroupB.chs.ass", "Show.S01E02.1080p.WEB.en.srt"]
        try withFiles(files) { folder in
            let first = folder.appendingPathComponent(files[0])
            let second = folder.appendingPathComponent(files[1])
            let firstMatches = SubtitleLocator.candidates(for: first, settings: SubtitleSettings(), interfaceLanguage: "en")
            let secondMatches = SubtitleLocator.candidates(for: second, settings: SubtitleSettings(), interfaceLanguage: "en")
            #expect(firstMatches.map(\.lastPathComponent) == ["Show.S01E02.1080p.WEB.en.srt"])
            #expect(secondMatches.map(\.lastPathComponent) == ["Show.S01E02.GroupB.chs.ass"])
        }
    }

    @Test func knownSubtitleTagsCanFollowTheExactStem() throws {
        let matches = ["show[Group].en.srt", "Show (Group).cc.srt", "Show._en-sdh.default.srt", "Show.track2.srt", "Show.track-2.srt"]
        try withFiles(["Show.mkv", "Show 2.en.srt", "Show (2).en.srt", "Show unrecognized.en.srt"] + matches) { folder in
            let media = folder.appendingPathComponent("Show.mkv")
            let found = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(), interfaceLanguage: "en")
            #expect(Set(found.map(\.lastPathComponent)) == Set(matches))
        }
    }

    @Test func equalLanguageAndScriptRankExactBeforeTaggedMatches() throws {
        let files = ["Show.S01E02.WEB.mkv", "Show.S01E02.WEB.srt", "Show.S01E02.WEB.sdh.srt", "Show.S01E02.GroupB.ass"]
        try withFiles(files) { folder in
            let media = folder.appendingPathComponent(files[0])
            let ranked = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: [], interfaceLanguage: "en")
            #expect(ranked.map(\.url.lastPathComponent) == [files[1], files[2]])
        }
    }

    @Test func scriptTokensRetainChineseForBilingualSubtitles() throws {
        let simplified = ["sc", "chs", "gb", "gbk", "hans", "zh-hans", "zh-cn", "简", "简体", "简中", "简日",
                          "sc&jp", "chs_jpn", "chs&jpn", "简日双语"]
        let traditional = ["tc", "cht", "big5", "hant", "zh-hant", "zh-tw", "zh-hk", "繁", "繁体", "繁體", "繁中", "繁日",
                           "tc&jp", "cht_jpn", "繁日雙語"]
        let files = ["Movie.mkv", "Movie.zh.srt", "Movie.en.srt"] + (simplified + traditional).map { "Movie.\($0).srt.txt" }
        try withFiles(files) { folder in
            let media = folder.appendingPathComponent("Movie.mkv")
            let candidates = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh", "en"], interfaceLanguage: "en")
            let byName = Dictionary(uniqueKeysWithValues: candidates.map { ($0.url.lastPathComponent, $0) })
            for token in simplified {
                let candidate = try #require(byName["Movie.\(token).srt.txt"])
                #expect(candidate.language == "zh" && candidate.script == .simplified, "\(token)")
                #expect(SubtitleLocator.language(fromSubtitle: candidate.url, relativeTo: media) == "zh")
            }
            for token in traditional {
                let candidate = try #require(byName["Movie.\(token).srt.txt"])
                #expect(candidate.language == "zh" && candidate.script == .traditional, "\(token)")
            }
            let chinese = try #require(byName["Movie.zh.srt"])
            let english = try #require(byName["Movie.en.srt"])
            #expect(chinese.language == "zh" && chinese.script == nil)
            #expect(english.language == "en" && english.script == nil)
        }
    }

    @MainActor @Test(arguments: ["zh-Hans", "zh-Hant", "en"])
    func rankingFollowsLanguageOrderBeforeTheInterfaceScript(_ interfaceLanguage: String) throws {
        let files = ["Movie.mkv", "Movie.en.ass", "Movie.chs.srt.txt", "Movie.cht.srt.txt", "Movie.srt"]
        try withFiles(files) { folder in
            let media = folder.appendingPathComponent("Movie.mkv")
            let chineseOrder = interfaceLanguage == "zh-Hant" ? [files[3], files[2]] : [files[2], files[3]]
            let chineseFirst = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh", "en"], interfaceLanguage: interfaceLanguage)
            let englishFirst = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["en", "zh"], interfaceLanguage: interfaceLanguage)
            #expect(chineseFirst.map(\.url.lastPathComponent) == chineseOrder + [files[1], files[4]])
            #expect(englishFirst.map(\.url.lastPathComponent) == [files[1]] + chineseOrder + [files[4]])
            for (ranked, languages, preferred) in [(chineseFirst, ["zh", "en"], chineseOrder[0]),
                                                   (englishFirst, ["en", "zh"], files[1])] {
                let decision = PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: false,
                    loadedSidecars: ranked.reversed().map { .init(url: $0.url, candidate: $0) },
                    languages: languages, interfaceLanguage: interfaceLanguage)
                let selected = try #require(decision.selection)
                #expect(resolved(selected) == .sidecar(folder.appendingPathComponent(preferred).resolvingSymlinksInPath()))
            }
        }
    }

    @MainActor @Test func forcedTracksRemainAvailableWhileFullOrExplicitTracksWinSelection() throws {
        let files = ["Movie.mkv", "Movie.chs.forced.srt.txt", "Movie.en.srt"]
        try withFiles(files) { folder in
            let media = folder.appendingPathComponent(files[0])
            let ranked = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: ["zh", "en"], interfaceLanguage: "zh-Hans")
            #expect(ranked.map(\.url.lastPathComponent) == Array(files.dropFirst()))
            let forced = ranked.map(\.isForced)
            #expect(forced == [true, false])

            let sidecars = ranked.map { DiscoveredSubtitle(url: $0.url, candidate: $0) }
            func selection(for loaded: [DiscoveredSubtitle], explicit: [URL] = [], userChose: Bool = false)
                -> PlaybackCoordinator.SubtitleOpenSelection? {
                PlaybackCoordinator.subtitleOpenDecision(isCurrentOpen: true, userChoseSubtitle: userChose,
                    explicitSubtitles: explicit, loadedSidecars: loaded,
                    languages: ["zh", "en"], interfaceLanguage: "zh-Hans").selection
            }
            #expect(resolved(selection(for: sidecars)) == .sidecar(folder.appendingPathComponent(files[2]).resolvingSymlinksInPath()))
            #expect(resolved(selection(for: Array(sidecars.prefix(1)))) == .sidecar(folder.appendingPathComponent(files[1]).resolvingSymlinksInPath()))
            #expect(selection(for: sidecars, explicit: [folder.appendingPathComponent("Requested.srt")]) == nil)
            #expect(selection(for: sidecars, userChose: true) == nil)
        }
    }

    @MainActor @Test func subtitleControllerParsesTheInnerExtension() throws {
        let files = ["Movie.en.srt.txt", "Movie.en.vtt.txt"]
        try withFiles(files) { folder in
            let controller = SubtitleController()
            let cases: [(name: String, contents: String, format: SubtitleFormat)] = [
                (files[0], "1\n00:00:01,000 --> 00:00:02,000\nFixture\n", .srt),
                (files[1], "00:01.000 --> 00:02.000\nFixture\n", .webVTT)
            ]
            for fixture in cases {
                let sidecar = folder.appendingPathComponent(fixture.name)
                try Data(fixture.contents.utf8).write(to: sidecar)
                controller.load(url: sidecar)
                #expect(controller.format == fixture.format)
                #expect(controller.cues.map(\.text) == ["Fixture"])
                #expect(controller.externalURL == sidecar)
            }
        }
    }

    @MainActor @Test func explicitlyLoadedPlainTextUsesSubtitleContentDetection() throws {
        let cases: [(name: String, contents: String, format: SubtitleFormat)] = [
            ("SubRip.txt", "1\n00:00:01,000 --> 00:00:02,000\nFixture\n", .srt),
            ("MPL2.txt", "[10][20]Fixture\n", .mpl2),
            ("TMP.txt", "00:00:01:Fixture\n", .tmp)
        ]
        try withFiles(cases.map(\.name)) { folder in
            let controller = SubtitleController()
            for fixture in cases {
                let url = folder.appendingPathComponent(fixture.name)
                try Data(fixture.contents.utf8).write(to: url)
                controller.load(url: url)
                #expect(controller.format == fixture.format)
                #expect(controller.cues.map(\.text) == ["Fixture"])
                #expect(controller.externalURL == url)
            }
        }
    }

    @Test func mpvStagingCopiesOnlyDoubledSubtitlesUnderTheirInnerExtension() throws {
        let files = ["Movie.en.SRT.TXT", "Movie.en.srt", "Movie.en.txt"]
        try withFiles(files) { folder in
            let source = folder.appendingPathComponent(files[0])
            let contents = Data("fixture".utf8)
            try contents.write(to: source)
            let scratch = folder.appendingPathComponent("Cache", isDirectory: true)
            let staged = try WebDAVClient.subtitlePlaybackURL(for: source, in: scratch)
            #expect(staged.lastPathComponent == "Movie.en.SRT")
            #expect(staged.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == scratch.standardizedFileURL.path)
            #expect(try Data(contentsOf: staged) == contents)
            #expect(try Data(contentsOf: source) == contents)
            for filename in files.dropFirst() {
                let file = folder.appendingPathComponent(filename)
                #expect(try WebDAVClient.subtitlePlaybackURL(for: file, in: scratch) == file)
            }
        }
    }

    /// The locator lists folders by their real path, which differs from the temporary folder's spelling.
    private func resolved(_ selection: PlaybackCoordinator.SubtitleOpenSelection?) -> PlaybackCoordinator.SubtitleOpenSelection? {
        if case .sidecar(let url)? = selection { return .sidecar(url.resolvingSymlinksInPath()) }
        return selection
    }

    private func withFiles(_ names: [String], _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in names {
            let file = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        try body(directory)
    }
}
