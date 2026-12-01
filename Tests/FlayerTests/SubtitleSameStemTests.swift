import Foundation
import Testing
@testable import Flayer

struct SubtitleSameStemTests {
    @Test func automaticMatchingRequiresTheVideoStemWithOptionalRecognizedTags() {
        let videoStem = "Show - 01"
        let cases: [(file: String, loads: Bool, language: String?)] = [
            ("Show - 01.ass", true, nil),
            ("show - 01.srt", true, nil),
            ("Show - 01.SRT.TXT", true, nil),
            ("Show - 01.sc.srt.txt", true, "zh"),
            ("Show - 01.zh-Hant&jpn.ass", true, "zh"),
            ("Show - 01.jp.srt", true, "ja"),
            ("Show - 01.[JP].ass", true, "ja"),
            ("Show - 01.uk.srt", true, "uk"),
            ("Show - 01.[UK].ass", true, "uk"),
            ("Show - 01 (Ukrainian).srt", true, "uk"),
            ("Show - 01.en.forced.sdh.cc.default.srt", true, "en"),
            ("Show - 01.track-2.ass", true, nil),
            ("Show - 01 [GroupB].chs.ass", true, "zh"),
            ("Show - 01 [H.265 HEVC-10bit WEB-DL FLAC 2.0 chs&jp].ass", true, "zh"),
            ("Show - 01 [ABCD1234].ass", true, nil),
            ("Show - 01 [ABCD1234.2k].ass", true, nil),
            ("Show - 01 [「EN」].ass", true, nil),
            ("Show - 01 (zh-TW).ass", true, "zh"),
            ("Show - 01 [S02].ass", false, nil),
            ("Show - 01 (UK).srt", false, nil),
            ("Show - 01 (UK en).srt", false, nil),
            ("Show - 01 (JP).srt", false, nil),
            ("Show - 01 (TW).srt", false, nil),
            ("Show - 01 (CN).srt", false, nil),
            ("Show - 01 (HK).srt", false, nil),
            ("Show - 01 v2.srt", false, nil),
            ("Show - 01 - 02.srt", false, nil),
            ("Show - 01 2.srt", false, nil),
            ("Show - 01.Part2.srt", false, nil),
            ("Show - 01 (2019).srt", false, nil),
            ("Show - 01 Kai.srt", false, nil),
            ("Show - 01 [v2].ass", false, nil),
            ("Show - 01 [H.265 WEB-DL v2].ass", false, nil),
            ("Show - 01 [WEB-v3].ass", false, nil),
            ("Show - 01 (v4).en.srt", false, nil),
            ("Show - 01v2.en.srt", false, nil),
            ("Show - 010.en.srt", false, nil),
            ("Show - 011.sc.srt.txt", false, nil),
            ("Show - 01.5.chs.ass", false, nil),
            ("Show - 01-02.chs.ass", false, nil),
            ("Show - 01 [2].en.srt", false, nil),
            ("Show - 01 [Part 2].en.srt", false, nil),
            ("Show - 01 [SeasonTwo Subs].en.srt", false, nil),
            ("Show - 01 [S02 WEB].en.srt", false, nil),
            ("Show - 01 [1080p Season 2].en.srt", false, nil),
            ("Show - 01 [chs 第二季].ass", false, nil),
            ("Show - 01 [II].en.srt", false, nil),
            ("Show - 01 [Movie].en.srt", false, nil),
            ("Show - 01 [Live Action].en.srt", false, nil),
            ("Show - 01 [Remake].en.srt", false, nil),
            ("Show - 01 [Remake Subs].en.srt", false, nil),
            ("Show - 01 [Ember].en.srt", false, nil),
            ("Show - 01 Brotherhood.en.srt", false, nil),
            ("Show - 01 - Pilot.en.srt", false, nil),
            ("Show - 01.jp.unknown.ass", false, nil),
            ("Show - 01 [EN].Part2.ass", false, nil),
            ("Show - 01 [EN.ass", false, nil),
            ("Show - 01.__.ass", false, nil),
            ("Show (JP) - 01.chs.ass", false, nil),
            ("Show (UK) - 01.chs.ass", false, nil),
            ("Show 2 - 01.chs.ass", false, nil),
            ("Show S01E01.chs.ass", false, nil),
            ("Show [01].chs.ass", false, nil),
            ("Other Show - 01.en.srt", false, nil)
        ]

        let folder = URL(fileURLWithPath: "/Fixtures/Subtitles", isDirectory: true)
        for row in cases {
            let file = folder.appendingPathComponent(row.file)
            let candidates = SubtitleLocator.rankedCandidates(forBase: videoStem, among: [file], interfaceLanguage: "en")
            #expect(candidates.map(\.url) == (row.loads ? [file] : []), "\(row.file)")
            #expect(candidates.first?.language == row.language, "\(row.file)")
        }
    }

    @Test func subtitlesBelongToTheMostSpecificSiblingVideoLocallyAndInPureRanking() throws {
        // Review folder 1: The Office S01E01 + [UK]
        try withFiles([
            "The Office S01E01.mkv",
            "The Office S01E01 [UK].mkv",
            "The Office S01E01.en.srt",
            "The Office S01E01 [UK].en.srt"
        ]) { folder in
            let baseVideo = folder.appendingPathComponent("The Office S01E01.mkv")
            let ukVideo = folder.appendingPathComponent("The Office S01E01 [UK].mkv")
            let baseSub = folder.appendingPathComponent("The Office S01E01.en.srt")
            let ukSub = folder.appendingPathComponent("The Office S01E01 [UK].en.srt")

            let pureBase = SubtitleLocator.rankedCandidates(
                forBase: "The Office S01E01", among: [baseSub, ukSub],
                preferredLanguages: ["en"], interfaceLanguage: "en",
                siblingVideos: [baseVideo, ukVideo])
            #expect(pureBase.map(\.url.lastPathComponent) == ["The Office S01E01.en.srt"])
            let pureUK = SubtitleLocator.rankedCandidates(
                forBase: "The Office S01E01 [UK]", among: [baseSub, ukSub],
                preferredLanguages: ["en"], interfaceLanguage: "en",
                siblingVideos: [baseVideo, ukVideo])
            #expect(pureUK.map(\.url.lastPathComponent) == ["The Office S01E01 [UK].en.srt"])

            expectAllLocalPaths(for: baseVideo, expected: ["The Office S01E01.en.srt"], preferredLanguage: "en")
            expectAllLocalPaths(for: ukVideo, expected: ["The Office S01E01 [UK].en.srt"], preferredLanguage: "en")
        }

        // Review folder 2: News + [20190102]
        try withFiles([
            "News.mkv",
            "News [20190102].mkv",
            "News [20190102].srt"
        ]) { folder in
            let newsVideo = folder.appendingPathComponent("News.mkv")
            let datedVideo = folder.appendingPathComponent("News [20190102].mkv")
            let datedSub = folder.appendingPathComponent("News [20190102].srt")

            let pureNews = SubtitleLocator.rankedCandidates(
                forBase: "News", among: [datedSub], interfaceLanguage: "en",
                siblingVideos: [newsVideo, datedVideo])
            #expect(pureNews.isEmpty)
            let pureDated = SubtitleLocator.rankedCandidates(
                forBase: "News [20190102]", among: [datedSub], interfaceLanguage: "en",
                siblingVideos: [newsVideo, datedVideo])
            #expect(pureDated.map(\.url.lastPathComponent) == ["News [20190102].srt"])

            expectAllLocalPaths(for: newsVideo, expected: [], preferredLanguage: "en")
            expectAllLocalPaths(for: datedVideo, expected: ["News [20190102].srt"], preferredLanguage: "en")
        }

        // Sibling shapes in both the video folder and a companion Subs/ folder
        let shapes = [" (Korean)", " [JP]", " [4K]", " [Kai Subs]"]
        for suffix in shapes {
            let baseStem = "Show S01E01"
            let longerStem = baseStem + suffix
            for prefix in ["", "Subs/"] {
                try withFiles([
                    "\(baseStem).mkv",
                    "\(longerStem).mkv",
                    "\(prefix)\(baseStem).en.srt",
                    "\(prefix)\(longerStem).en.srt",
                    "\(prefix)\(longerStem).srt"
                ]) { folder in
                    let baseVideo = folder.appendingPathComponent("\(baseStem).mkv")
                    let longerVideo = folder.appendingPathComponent("\(longerStem).mkv")
                    expectAllLocalPaths(for: baseVideo, expected: ["\(baseStem).en.srt"], preferredLanguage: "en")
                    expectAllLocalPaths(for: longerVideo,
                                        expected: ["\(longerStem).en.srt", "\(longerStem).srt"],
                                        preferredLanguage: "en")
                }
            }
        }
    }

    @Test func reverseCaseKeepsBaseSubtitlesWhenLongerSiblingHasNone() throws {
        let pairs = [
            ("The Office S01E01", "The Office S01E01 [UK]"),
            ("News", "News [20190102]")
        ]
        for (baseStem, longerStem) in pairs {
            try withFiles([
                "\(baseStem).mkv",
                "\(longerStem).mkv",
                "\(baseStem).en.srt",
                "\(baseStem).srt"
            ]) { folder in
                let baseVideo = folder.appendingPathComponent("\(baseStem).mkv")
                let longerVideo = folder.appendingPathComponent("\(longerStem).mkv")
                expectAllLocalPaths(for: baseVideo, expected: ["\(baseStem).en.srt", "\(baseStem).srt"], preferredLanguage: "en")
                expectAllLocalPaths(for: longerVideo, expected: [], preferredLanguage: "en")
            }
        }
    }

    /// The sibling video's name is compared without regard to case: a longer-named video spelled in another case still
    /// owns its subtitle.
    @Test func aLongerNamedSiblingInAnotherLetterCaseStillOwnsItsSubtitle() throws {
        try withFiles(["V.mkv", "v [uk].mkv", "V.en.srt", "V [UK].en.srt"]) { folder in
            expectAllLocalPaths(for: folder.appendingPathComponent("V.mkv"), expected: ["V.en.srt"], preferredLanguage: "en")
            expectAllLocalPaths(for: folder.appendingPathComponent("v [uk].mkv"), expected: ["V [UK].en.srt"], preferredLanguage: "en")
        }
    }

    @Test func threeNestedSiblingVideoNamesEachKeepOnlyTheirOwnSubtitles() throws {
        let chains: [(String, String, String)] = [
            ("Show", "Show [4K]", "Show [4K][UK]"),
            ("Show", "Show [JP]", "Show [JP][4K]"),
            ("Show", "Show [A]", "Show [A][4K]")
        ]
        for (v0, v1, v2) in chains {
            for prefix in ["", "Subs/"] {
                try withFiles([
                    "\(v0).mkv",
                    "\(v1).mkv",
                    "\(v2).mkv",
                    "\(prefix)\(v0).en.srt",
                    "\(prefix)\(v1).en.srt",
                    "\(prefix)\(v2).en.srt"
                ]) { folder in
                    expectAllLocalPaths(for: folder.appendingPathComponent("\(v0).mkv"),
                                        expected: ["\(v0).en.srt"], preferredLanguage: "en")
                    expectAllLocalPaths(for: folder.appendingPathComponent("\(v1).mkv"),
                                        expected: ["\(v1).en.srt"], preferredLanguage: "en")
                    expectAllLocalPaths(for: folder.appendingPathComponent("\(v2).mkv"),
                                        expected: ["\(v2).en.srt"], preferredLanguage: "en")
                }
            }
        }
    }

    @Test func nonVideoSiblingsAndSameStemContainersDoNotStealSubtitles() throws {
        try withFiles([
            "The Office S01E01.mkv",
            "The Office S01E01.mp4",
            "The Office S01E01 [UK].nfo",
            "The Office S01E01 [UK].mp3",
            "The Office S01E01 [UK].m3u8",
            "The Office S01E01 [UK].txt",
            "The Office S01E01.en.srt",
            "The Office S01E01 [UK].en.srt"
        ]) { folder in
            // A directory whose name ends with a video extension is not a video file either.
            let fakeVideoDir = folder.appendingPathComponent("The Office S01E01 [4K].mkv", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeVideoDir, withIntermediateDirectories: false)
            let fourKSub = folder.appendingPathComponent("The Office S01E01 [4K].en.srt")
            try Data().write(to: fourKSub)

            let mkv = folder.appendingPathComponent("The Office S01E01.mkv")
            let mp4 = folder.appendingPathComponent("The Office S01E01.mp4")
            let expected = [
                "The Office S01E01 [4K].en.srt",
                "The Office S01E01 [UK].en.srt",
                "The Office S01E01.en.srt"
            ]
            expectAllLocalPaths(for: mkv, expected: expected, preferredLanguage: "en")
            expectAllLocalPaths(for: mp4, expected: expected, preferredLanguage: "en")

            // Pure ranking also ignores non-video URLs passed in siblingVideos.
            let pure = SubtitleLocator.rankedCandidates(
                forBase: "The Office S01E01",
                among: [folder.appendingPathComponent("The Office S01E01 [UK].en.srt")],
                preferredLanguages: ["en"], interfaceLanguage: "en",
                siblingVideos: [
                    folder.appendingPathComponent("The Office S01E01 [UK].nfo"),
                    folder.appendingPathComponent("The Office S01E01 [UK].mp3"),
                    fakeVideoDir
                ])
            #expect(pure.map(\.url.lastPathComponent) == ["The Office S01E01 [UK].en.srt"])
        }
    }

    private func expectAllLocalPaths(for media: URL, expected: [String], preferredLanguage: String) {
        let info = SubtitleLocator.candidatesWithInfo(for: media, preferredLanguages: [preferredLanguage],
                                                      interfaceLanguage: "en")
        #expect(info.map(\.url.lastPathComponent) == expected, "candidatesWithInfo: \(media.lastPathComponent)")
        let legacy = SubtitleLocator.candidates(for: media, settings: SubtitleSettings(),
                                                interfaceLanguage: "en", preferredLanguage: preferredLanguage)
        #expect(legacy.map(\.lastPathComponent) == expected, "candidates: \(media.lastPathComponent)")
        let best = SubtitleLocator.bestMatch(for: media, preferredLanguage: preferredLanguage, interfaceLanguage: "en")
        #expect(best?.lastPathComponent == expected.first, "bestMatch: \(media.lastPathComponent)")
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
