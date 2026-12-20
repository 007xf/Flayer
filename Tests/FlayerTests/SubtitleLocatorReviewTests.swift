import Foundation
import Testing
@testable import Flayer

struct SubtitleLocatorReviewTests {
    @Test func localAutoDiscoveryStaysInRealMediaAndCompanionFolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("flayer-locator-" + UUID().uuidString, isDirectory: true)
        let mediaDir = root.appendingPathComponent("media", isDirectory: true)
        let otherDir = root.appendingPathComponent("other", isDirectory: true)
        let realSubs = mediaDir.appendingPathComponent("Subtitles", isDirectory: true)
        try fm.createDirectory(at: realSubs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let video = mediaDir.appendingPathComponent("Series.S01E01.mkv")
        let exact = mediaDir.appendingPathComponent("Series.S01E01.srt")
        let traditional = realSubs.appendingPathComponent("Series.S01E01.zh-Hant.srt")
        let unrelatedEpisode = realSubs.appendingPathComponent("Series.S01E02.zh-Hant.srt")
        let otherSubtitle = otherDir.appendingPathComponent("Series.S01E01.zh-CN.srt")
        for file in [video, exact, traditional, unrelatedEpisode, otherSubtitle] { try Data().write(to: file) }
        try fm.createSymbolicLink(at: mediaDir.appendingPathComponent("Subs"), withDestinationURL: otherDir)
        try fm.createSymbolicLink(at: mediaDir.appendingPathComponent("Series.S01E01.en.srt"), withDestinationURL: otherSubtitle)
        try fm.createDirectory(at: mediaDir.appendingPathComponent("Series.S01E01.ja.srt"), withIntermediateDirectories: false)
        let found = SubtitleLocator.candidatesWithInfo(for: video, preferredLanguages: ["zh"], interfaceLanguage: "zh-Hant")
        #expect(found.map(\.url.lastPathComponent) == [traditional.lastPathComponent, exact.lastPathComponent])
        #expect(found.first?.script == .traditional)
    }

    @Test(arguments: SubtitleLocatorReviewTests.reviewPairs)
    func reviewedPairsRequireTheSameStemBeforeTags(_ fixture: SidecarNameFixture) async throws {
        for (videoStem, subtitleStem, matches) in fixture.directions {
            try await checkPaths(videoStem: videoStem, subtitleName: "\(subtitleStem).chs.ass", matches: matches)
        }
    }

    @Test(arguments: SubtitleLocatorReviewTests.reviewStems)
    func reviewedSuffixesMustConsistOfRecognizedTags(_ fixture: StemFixture) async throws {
        try await checkPaths(videoStem: fixture.videoStem, subtitleName: fixture.subtitleName, matches: fixture.matches)
    }

    private func checkPaths(videoStem: String, subtitleName: String, matches: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let videoName = "\(videoStem).mkv"
        let video = directory.appendingPathComponent(videoName)
        let subtitle = directory.appendingPathComponent(subtitleName)
        try Data().write(to: video)
        try Data().write(to: subtitle)
        let expected = matches ? [subtitleName] : []

        let local = SubtitleLocator.candidatesWithInfo(for: video, preferredLanguages: ["zh"], interfaceLanguage: "zh-Hans")
        #expect(local.map(\.url.lastPathComponent) == expected, "Local: \(videoName) / \(subtitleName)")

        let driveFolder = URL(string: "https://dav.example.com/Movies/")!
        var source = MediaSource(url: driveFolder.appendingPathComponent(videoName), kind: .url)
        source.driveID = "example"
        let drive = SidecarDrive(source: source, names: [subtitleName]) { _ in subtitle }
        let remote = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "zh-Hans")
        #expect(remote.map(\.url.lastPathComponent) == expected, "Drive: \(videoName) / \(subtitleName)")
        #expect(drive.attempts == expected, "Drive download: \(videoName) / \(subtitleName)")
    }

    struct StemFixture: Sendable, CustomTestStringConvertible {
        let subtitleName: String
        let matches: Bool
        let videoStem: String

        init(_ subtitleName: String, matches: Bool = false, videoStem: String = "Show - 01") {
            self.subtitleName = subtitleName
            self.matches = matches
            self.videoStem = videoStem
        }

        var testDescription: String { "\(videoStem) / \(subtitleName)" }
    }

    private static let reviewPairs: [SidecarNameFixture] = [
        .init("C01", "Hana Yori Dango (TW) - 01", "Hana Yori Dango (JP) - 01"),
        .init("C02", "The Office (UK) - 01", "The Office - 01"),
        .init("C03", "Show (Thai) - 01", "Show - 01"),
        .init("C04", "Show (Korean) - 01", "Show (Japanese) - 01"),
        .init("C05", "Show [CN] - 01", "Show [HK] - 01"),
        .init("C06", "Show (US) - 01", "Show (UK) - 01"),
        .init("C07", "Shameless (UK) - S01E01", "Shameless - S01E01"),
        .init("C08", "Show - 01 新版", "Show - 01"),
        .init("C09", "Show - 01 Kai", "Show - 01"),
        .init("C10", "Show - 01 Brotherhood", "Show - 01"),
        .init("C11", "Show - 01 総集編", "Show - 01"),
        .init("C12", "某剧 第01集 真人版", "某剧 第01集"),
        .init("C13", "Show - 01 Live Action", "Show - 01"),
        .init("C14", "Show.S01E01.Live.Action.1080p", "Show.S01E01.1080p"),
        .init("C15", "Show - 01 外伝", "Show - 01"),
        .init("C16", "Show.S01E01.Gaiden", "Show.S01E01"),
        .init("C17", "Show2 - 01", "Show - 01"),
        .init("C18", "Show X - 01", "Show - 01"),
        .init("C19", "Show I - 01", "Show II - 01"),
        .init("C20", "[1080p Season 2] Show - 01", "Show - 01"),
        .init("C21", "Show - 01 [S2 WEB]", "Show - 01"),
        .init("C22", "Show - 01 [chs 第二季]", "Show - 01"),
        .init("C23", "Show - 01 [1080p Season 2]", "Show - 01 [1080p]"),
        .init("C24", "Show 2nd Season - 01", "Show - 01"),
        .init("C25", "Show Season 2 - 01", "Show - 01"),
        .init("C26", "Show S02 - 01", "Show S01 - 01"),
        .init("C27", "Show 第二期 - 01", "Show - 01"),
        .init("C28", "ショー 第2期 第01話", "ショー 第01話"),
        .init("C29", "ショー 続 - 01", "ショー - 01"),
        .init("C30", "ショー2 - 01", "ショー - 01"),
        .init("C31", "Show Movie - 01", "Show - 01"),
        .init("C32", "Show - 01 [OVA]", "Show - 01"),
        .init("C33", "Show OVA - 01", "Show - 01"),
        .init("C34", "Show - SP01", "Show - 01"),
        .init("C35", "Show - 01.5", "Show - 01"),
        .init("C36", "Show - 01 Recap", "Show - 01"),
        .init("C37", "Show - 01-02", "Show - 01"),
        .init("C38", "Show - 01+02", "Show - 01"),
        .init("C39", "Show - 01 & 02", "Show - 01"),
        .init("C40", "Show - 01~02", "Show - 01"),
        .init("C41", "Show E01E02", "Show E01"),
        .init("C42", "Show - 01", "Show S02E01"),
        .init("C43", "Other Show - 01", "Show - 01"),
        .init("C44", "Show (2019) - 01", "Show (2009) - 01"),
        .init("C45", "Show [2019] - 01", "Show - 01"),
        .init("C46", "Show - 01 (2019)", "Show - 01"),
        .init("C47", "Show (Remake) - 01", "Show - 01"),
        .init("C48", "Show - 01 Remake", "Show - 01"),
        .init("C49", "Ｓｈｏｗ２ － ０１", "Show - 01"),
        .init("C50", "Show Ⅱ - 01", "Show - 01"),
        .init("C51", "Show 二 - 01", "Show - 01"),
        .init("C52", "Show Second - 01", "Show - 01"),
        .init("C53", "Show The Final - 01", "Show - 01"),
        .init("C54", "[Grp] Show S2 [01][1080p]", "[Grp] Show [01][1080p]"),
        .init("C55", "[Grp][Show S2][01][1080P]", "[Grp][Show][01][1080P]"),
        .init("C56", "[Grp][Show][S2][01]", "[Grp][Show][01]"),
        .init("C57", "[Grp][Show][第二季][01][1080P]", "[Grp][Show][01][1080P]"),
        .init("C58", "[Grp][Show][01][1080P][第二季]", "[Grp][Show][01][1080P]"),
        .init("C59", "[Grp][Show][01][Movie]", "[Grp][Show][01]"),
        .init("C60", "某剧 第01集 第二季", "某剧 第01集"),
        .init("C61", "某剧2 第01集", "某剧 第01集"),
        .init("C62", "某剧 续集 第01集", "某剧 第01集"),
        .init("C63", "Show - 01 (Live Action)", "Show - 01"),
        .init("C64", "Show - 01 [TV]", "Show - 01"),
        .init("C65", "Show - 01 The Movie", "Show - 01"),
        .init("C66", "Show.S01E01.US", "Show.S01E01"),
        .init("C67", "Show - 01 劇場版", "Show - 01"),
        .init("C68", "Show 1x01", "Show 2x01"),
        .init("C69", "[DBD-Raws][Seitokai no Ichizon][01][1080P]", "[DBD-Raws][Seitokai no Ichizon Lv.2][01][1080P]"),
        .init("C70", "Café - 01", "Cafe - 01"),
        .init("C71", "Show - 01 [I]", "Show - 01"),
        .init("C72", "Show Third - 01", "Show - 01"),
        .init("C73", "ショー セカンドシーズン - 01", "ショー - 01"),
        .init("C74", "某剧 第2部 第01集", "某剧 第01集"),
        .init("C75", "Show - 01 Shin", "Show - 01"),
        .init("C76", "某剧 第01集 重制版", "某剧 第01集"),
        .init("C77", "Show (JP) - 01", "Show - 01"),
        .init("C78", "Show [Mandarin] - 01", "Show [Cantonese] - 01"),
        .init("C79", "Show - 01 Part 2", "Show - 01"),
        .init("C80", "Show - 01 Cour 2", "Show - 01"),
        .init("P01", "[GroupA] Show - 01 [1080p]", "[GroupB] Show - 01 [720p]"),
        .init("P02", "[SubsPlease] Show - 01 (1080p) [ABCD1234]", "[Erai-raws] Show - 01 [720p]"),
        .init("P03", "Show.S01E02.1080p.WEB-GrpA", "Show.S01E02.720p.WEB-GrpB"),
        .init("P04", "Show.S01E02.1080p.BluRay.x264", "Show.S01E02.HDTV.x264-LOL"),
        .init("P05", "[Nekomoe kissaten][Show][01][1080p][CHS]", "[VCB-Studio] Show [01][Ma10p_1080p][x265_flac]"),
        .init("P06", "[DBD-Raws][Seitokai no Ichizon][01][1080P][BDRip][HEVC-10bit][FLAC]", "[Snow-Raws] Seitokai no Ichizon 第01話 (BD 1920x1080 HEVC-YUV420P10 FLAC)"),
        .init("P07", "某剧 第01集 1080p", "某剧 第1集"),
        .init("P08", "Show - 01 [1080p]", "Show - 01 [BDRip 720p x264 AAC]"),
        .init("P09", "Show S01E01", "Show 1x01"),
        .init("P10", "Ｓｈｏｗ － ０１", "Show - 01"),
        .init("P11", "ｼｮｰ - 01", "ショー - 01"),
        .init("P12", "Cafe\u{301} - 01", "Caf\u{E9} - 01", matchingDirection: .both),
        .init("P13", "Show - 01 - Pilot", "Show - 01"),
        .init("P14", "[Grp] Show - 01 [1080p]", "Show - 01"),
        .init("P15", "[Grp] Show [01][1080p]", "[Grp] Show - 01 [720p]"),
    ]

    private static let reviewStems: [StemFixture] = [
        .init("Show - 01 [S2].chs.ass"),
        .init("Show - 01 [第二季].chs.ass"),
        .init("Show - 01 [Season 2].chs.ass"),
        .init("Show - 01 (2).ass"),
        .init("Show - 01 [Part 2].ass"),
        .init("Show - 01 [II].ass"),
        .init("Show - 01 [X].ass"),
        .init("Show - 01 2.ass"),
        .init("Show - 01 [1080p Season 2].ass"),
        .init("Show - 01 [S2 WEB].ass"),
        .init("Show - 01 [chs 第二季].ass"),
        .init("Show - 010.ass"),
        .init("Show - 01v2.ass"),
        .init("Show - 01.5.ass"),
        .init("Show - 01-02.ass"),
        .init("Show - 01 [2019].ass"),
        .init("Show - 01 (Live Action).ass"),
        .init("Show - 01 Kai.ass"),
        .init("Show - 01.ii.ass"),
        .init("Show - 01 [Movie].ass"),
        .init("Show - 01.ass", matches: true),
        .init("Show - 01.en.srt", matches: true),
        .init("Show - 01.zh-Hans.ass", matches: true),
        .init("Show - 01.chs&jpn.ass", matches: true),
        .init("Show - 01[chs].ass", matches: true),
        .init("Show - 01.sc.srt.txt", matches: true),
        .init("Show - 01.tc.srt.txt", matches: true),
        .init("Show - 01.forced.en.srt", matches: true),
        .init("Show - 01 [GroupB].chs.ass", matches: true),
        .init("Show - 01.SC.SRT.TXT", matches: true),
        .init("Show - 01 (UK).ass"),
        .init("Show - 01 [Thai].ass", matches: true),
        .init("Show - 01 [ABCD1234].ass", matches: true),
        .init("Show - 01 [v2].ass"),
        .init("Show 2.srt", videoStem: "Show"),
        .init("Show.II.srt", videoStem: "Show"),
        .init("Show (2019).srt", videoStem: "Show"),
        .init("Show.Part.2.srt", videoStem: "Show"),
    ]
}
