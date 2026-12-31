import AppKit
import Foundation
import Testing
@testable import Flayer

/// `Flayer --render-ui --sample-text latin`: the invented sample data of the pictures in English, and no change at all in the default mode.
/// The mode is process-wide; every test that turns it on does so through `FlayerRenderSampleText.scoped`, which puts it back, and the
/// suite runs serially.
@Suite("Render sample text", .serialized)
@MainActor struct FlayerRenderSampleTextTests {
    private var names: [String] { FlayerRenderSurfaces.all.map(\.name) }

    // MARK: Option

    @Test func theOptionParsesDefaultLatinAndAbsent() throws {
        let base = ["--render-ui", "--out", "/tmp/x", "--surface", "home-many"]
        #expect(try FlayerRenderOptions.parse(base, knownSurfaces: names).sampleText == .default)
        #expect(try FlayerRenderOptions.parse(base + ["--sample-text", "default"], knownSurfaces: names).sampleText == .default)
        #expect(try FlayerRenderOptions.parse(base + ["--sample-text", "latin"], knownSurfaces: names).sampleText == .latin)
        // The option changes nothing else: neither the file name suffixes nor the other run-wide options.
        let plain = try FlayerRenderOptions.parse(base, knownSurfaces: names)
        let latin = try FlayerRenderOptions.parse(base + ["--sample-text", "latin"], knownSurfaces: names)
        #expect(latin.accessibilityFlags == plain.accessibilityFlags && latin.language == plain.language)
        var expected = plain
        expected.sampleText = .latin
        #expect(latin == expected)
        #expect(try FlayerRenderOptions.parse(base + ["--sample-text", "default"], knownSurfaces: names) == plain)
    }

    @Test func aWrongValueOrNoValueIsAParseError() {
        let base = ["--render-ui", "--out", "/tmp/x"]
        for arguments in [base + ["--sample-text", "chinese"], base + ["--sample-text", "Latin"], base + ["--sample-text"], base + ["--sample-text", "--list"]] {
            #expect(throws: FlayerRenderOptions.ParseError.self, "\(arguments)") { try FlayerRenderOptions.parse(arguments, knownSurfaces: names) }
        }
        #expect(FlayerRenderOptions.usage.contains("--sample-text default|latin"))
    }

    @Test func theModeIsFoundBeforeTheRestIsParsedAndIsPutBackAfterwards() {
        #expect(FlayerRenderOptions.sampleTextArgument(in: ["--render-ui", "--out", "/tmp/x"]) == .default)
        #expect(FlayerRenderOptions.sampleTextArgument(in: ["--render-ui", "--sample-text", "latin"]) == .latin)
        #expect(FlayerRenderOptions.sampleTextArgument(in: ["--render-ui", "--sample-text", "nonsense"]) == .default)
        #expect(FlayerRenderSampleText.mode == .default)
        let inside = FlayerRenderSampleText.scoped(.latin) { (FlayerRenderSampleText.mode, FlayerRenderSampleText.pick("中文", latin: "English")) }  // l10n-ignore
        #expect(inside.0 == .latin && inside.1 == "English")
        #expect(FlayerRenderSampleText.mode == .default)
        #expect(FlayerRenderSampleText.pick("中文", latin: "English") == "中文")  // l10n-ignore
        // An error inside the scope also puts the mode back.
        struct Boom: Error {}
        #expect(throws: Boom.self) { try FlayerRenderSampleText.scoped(.latin) { throw Boom() } }
        #expect(FlayerRenderSampleText.mode == .default)
    }

    @Test func theLatinCheckAcceptsLatinDigitsAndPunctuationAndRejectsOtherScripts() {
        for text in ["Night Ward S02E05.mkv", "Platform Seven (2020).mkv", "Fixture room · night radio", "Café Señor – Ångström … ’ok’", "3840×2160P FLAC", "[S01][01]"] {
            #expect(FlayerRenderSampleText.isLatinOnly(text), "\(text)")
        }
        for text in ["夜班医生", "Night 医生", "【S01】", "日本語", "Привет", "한국어", "ひらがな"] {  // l10n-ignore
            #expect(!FlayerRenderSampleText.isLatinOnly(text), "\(text)")
        }
    }

    // MARK: Latin mode

    /// Every string reachable from a value (structs, enums, collections, tuples, optionals; URLs as their decoded path and address).
    /// Class instances (pictures) are not entered.
    private func strings(in value: Any, depth: Int = 0) -> [String] {
        if let text = value as? String { return [text] }
        if let url = value as? URL { return [url.path, url.absoluteString.removingPercentEncoding ?? url.absoluteString] }
        guard depth < 14 else { return [] }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .class { return [] }
        return mirror.children.flatMap { strings(in: $0.value, depth: depth + 1) }
    }

    private func homeModel() -> HomeModel {
        let rows = FlayerRenderHomeFixture.many.enumerated().map { index, spec in
            HomeMediaRow(mediaID: Int64(index + 1), url: URL(fileURLWithPath: "/fixture/\(spec.file)"), libraryTitle: (spec.file as NSString).deletingPathExtension,
                         duration: spec.duration, lastPlayed: Date(timeIntervalSince1970: 1_800_000_000 - spec.hoursAgo * 3600), resumePosition: spec.resume,
                         watched: spec.watched, identity: nil)
        }
        return HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows)
    }

    /// The sample lists this change covers, each as its name and its strings, in the mode that is on right now.
    private func coveredLists() -> [(name: String, strings: [String])] {
        let model = homeModel()
        var lists: [(String, [String])] = [
            ("home specs: many", FlayerRenderHomeFixture.many.map(\.file)),
            ("home specs: few", FlayerRenderHomeFixture.few.map(\.file)),
            ("home specs: mixedRecents", FlayerRenderHomeFixture.mixedRecents.map(\.file)),
            ("home specs: earlierRecents", FlayerRenderHomeFixture.earlierRecents.map(\.file)),
            ("home specs: longRecents", FlayerRenderHomeFixture.longRecents.map(\.file)),
            ("home titles of the many scene (as the home page names them)", model.allTitles.map(\.displayTitle)),
            ("fixture recent files", FlayerRenderFixture.recentTitles.map(\.file)),
            ("fixture live room titles", FlayerRenderFixture.liveRoomTitles),
            ("fixture audio tracks", strings(in: FlayerRenderFixture.sampleAudioTracks)),
            ("fixture subtitle tracks", strings(in: FlayerRenderFixture.sampleSubtitleTracks)),
            ("fixture chapters", strings(in: FlayerRenderFixture.sampleChapters)),
            ("fixture live variants", strings(in: FlayerRenderFixture.sampleLiveVariants)),
            ("fixture live lines", strings(in: FlayerRenderFixture.sampleLiveLines)),
            ("fixture second subtitle line", [FlayerRenderFixture.secondarySubtitleText]),
            ("detail cast names and roles", FlayerRenderDetail.castNames.flatMap { [$0.0, $0.1] }),
            ("drive detail film details", strings(in: FlayerRenderSurfaces.driveFilmDetails())),
            ("drive detail series details", strings(in: FlayerRenderSurfaces.driveSeriesDetails())),
            ("drive bracketed folder names", FlayerRenderSurfaces.bracketedFolderNames),
            ("drive numbered specials names", FlayerRenderSurfaces.numberedSpecialsNames),
            ("drive sample series folder", [FlayerRenderSurfaces.sampleSeriesFolderName]),
            ("menu bar recent names", FlayerRenderSurfaces.menuRecentNames),
            ("match dialog candidates", strings(in: HomeMatchFixture.candidateRows)),
            ("audio fake devices", [AudioEffectFixtureSource.speakers.name, AudioEffectFixtureSource.usbHeadset.name, AudioEffectFixtureSource.hdmi.name]),
            ("transcription prompt", [FlayerRenderSurfaces.fixturePrompt]),
        ]
        // The detail page fixtures of the scenes the pictures use: the local reading (file names and paths), the TMDB details, the seasons.
        let scenes: [FlayerRenderDetail.Scene] = [.film, .filmFewCast, .filmLongOverview, .filmOverviewExpanded, .series, .series60, .seriesSources, .noMatch, .unavailable]
        for scene in scenes {
            guard let title = FlayerRenderDetail.pick(scene)(model) else { continue }
            let fixture = FlayerRenderDetail.fixture(scene, title: title)
            lists.append(("detail fixture \(scene)", strings(in: fixture.local) + strings(in: fixture.enrichment as Any) + strings(in: fixture.seasons)))
        }
        return lists.map { (name: $0.0, strings: $0.1) }
    }

    @Test func inLatinModeNoCoveredSampleListHoldsACharacterOutsideLatinScript() {
        let lists = FlayerRenderSampleText.scoped(.latin) { coveredLists() }
        #expect(lists.count >= 28, "the walk reaches the home specs, the fixture tables, the drive tables and the detail scenes")
        for list in lists {
            #expect(!list.strings.isEmpty, "\(list.name) has strings to check")
            for text in list.strings { #expect(FlayerRenderSampleText.isLatinOnly(text), "\(list.name): \"\(text)\"") }
        }
        // The check can see the difference: the same walk in the default mode finds Chinese in the lists this change replaces.
        let chinese = coveredLists().filter { list in list.strings.contains { !FlayerRenderSampleText.isLatinOnly($0) } }.map(\.name)
        for name in ["home specs: many", "fixture chapters", "detail cast names and roles", "drive bracketed folder names", "menu bar recent names", "audio fake devices"] {
            #expect(chinese.contains(name), "\(name) is Chinese in the default mode")
        }
        #expect(FlayerRenderSampleText.mode == .default)
    }

    @Test func inLatinModeATitleHasTheSameNameEverywhereAndKeepsItsPlace() {
        let defaultSpecs = FlayerRenderHomeFixture.many + FlayerRenderHomeFixture.few + FlayerRenderHomeFixture.mixedRecents
        let latinSpecs = FlayerRenderSampleText.scoped(.latin) { FlayerRenderHomeFixture.many + FlayerRenderHomeFixture.few + FlayerRenderHomeFixture.mixedRecents }
        #expect(defaultSpecs.count == latinSpecs.count)
        // Only the names change: durations, resume points, watched flags and times are the same row for row.
        for (zh, en) in zip(defaultSpecs, latinSpecs) {
            #expect(zh.duration == en.duration && zh.resume == en.resume && zh.watched == en.watched && zh.hoursAgo == en.hoursAgo)
        }
        // One file name is one file name: the same default name gets the same latin name in every list, and two default names never share one.
        var latinOf: [String: String] = [:]
        for (zh, en) in zip(defaultSpecs, latinSpecs) {
            if let known = latinOf[zh.file] { #expect(known == en.file, "\(zh.file) is named \(known) and \(en.file)") }
            latinOf[zh.file] = en.file
        }
        #expect(Set(latinOf.values).count == latinOf.count, "two different default names share a latin name")
        // The home page built from the rows has the same shape in both modes (same titles in the same places), so seeded posters and the
        // played rows that are keyed by a title still line up.
        let zhModel = homeModel()
        let enModel = FlayerRenderSampleText.scoped(.latin) { homeModel() }
        #expect(zhModel.allTitles.count == enModel.allTitles.count)
        for (zh, en) in zip(zhModel.allTitles, enModel.allTitles) {
            #expect(zh.kind == en.kind && zh.year == en.year && zh.progress == en.progress && zh.isUnfinished == en.isUnfinished && zh.items.count == en.items.count)
        }
        #expect(Set(enModel.allTitles.map(\.key)).count == enModel.allTitles.count, "latin keys are unique")
        #expect(zhModel.hero?.displayTitle == "夜班医生" && enModel.hero?.displayTitle == "Night Ward")  // l10n-ignore
        // The film and the series the detail pages open carry the same latin name as the home tiles and the drive page of the same film.
        let film = FlayerRenderSampleText.scoped(.latin) { FlayerRenderDetail.pick(.film)(enModel) }
        #expect(film?.displayTitle == "Platform Seven")
        #expect(FlayerRenderSampleText.scoped(.latin) { FlayerRenderSurfaces.driveFilmDetails().title } == "Platform Seven")
        let candidates = FlayerRenderSampleText.scoped(.latin) { HomeMatchFixture.candidateRows.map(\.0) }
        #expect(candidates.contains("Night Ward") && enModel.hero?.displayTitle == "Night Ward")
        #expect(FlayerRenderSampleText.mode == .default)
    }

    // MARK: Default mode

    @Test func inDefaultModeTheHomeSpecsAndTheOtherTablesAreWhatTheyWereBefore() {
        #expect(FlayerRenderSampleText.mode == .default)
        let many = FlayerRenderHomeFixture.many
        #expect(many.count == 27)
        #expect(many.first?.file == "夜班医生 S02E05.mkv" && many.first?.duration == 2700 && many.first?.resume == 1980 && many.first?.hoursAgo == 1)  // l10n-ignore
        #expect(many[2].file == "第七号站台 (2020).mkv" && many[2].duration == 7200 && many[2].resume == 3480)  // l10n-ignore
        #expect(many[8].file == "群星之下 S01E04.mkv")  // l10n-ignore
        #expect(many[11].file == "Night Harbor (2022).mkv")
        #expect(many.last?.file == "落日大道 (2006).mkv" && many.last?.hoursAgo == 190)  // l10n-ignore
        let few = FlayerRenderHomeFixture.few
        #expect(few.map(\.file) == ["深海灯塔 (2021).mkv", "纸鸢 (2016).mkv", "雾港 (2019).mkv", "Night Harbor (2022).mkv"])  // l10n-ignore
        #expect(FlayerRenderHomeFixture.mixedRecents.map(\.file) == ["夜班医生 第01集.mkv", "山间航拍记录.mkv", "未命名录像.mkv", "第七号站台 (2020).mkv", "海边日落片段.mkv", "会议录屏.mkv"])  // l10n-ignore
        #expect(FlayerRenderFixture.recentTitles.map(\.file) == ["Alpine Trail 4K.mkv", "山间徒步 航拍记录.mp4", "Deep Sea S01E03.mp4", "Lecture 12 - Thermodynamics.mp4", "深夜食堂 第三集.mkv", "Concert 2024-06-08.mkv"])  // l10n-ignore
        #expect(FlayerRenderFixture.liveRoomTitles.last == "Fixture room · 深夜电台")  // l10n-ignore
        #expect(FlayerRenderFixture.sampleChapters.map(\.title) == ["开场", "山脊", "雪线", "冰湖", "日落"])  // l10n-ignore
        #expect(FlayerRenderFixture.sampleSubtitleTracks.map(\.title) == ["简体中文", "English", "日本語"])  // l10n-ignore
        #expect(FlayerRenderFixture.secondarySubtitleText == "等光线到达山脊再按快门。")  // l10n-ignore
        #expect(FlayerRenderDetail.castNames.first?.0 == "林知夏" && FlayerRenderDetail.castNames.first?.1 == "苏念" && FlayerRenderDetail.castNames.count == 12)  // l10n-ignore
        #expect(FlayerRenderSurfaces.bracketedFolderNames.first == "【S01】【01】【晨间集合】【HEVC 3840×2160P FLAC】.mkv" && FlayerRenderSurfaces.bracketedFolderNames.count == 8)  // l10n-ignore
        #expect(FlayerRenderSurfaces.numberedSpecialsNames == ["01.mkv", "02.mkv", "03.mkv", "04.mkv", "【1080P】.mkv", "2006.mkv"])  // l10n-ignore
        #expect(FlayerRenderSurfaces.sampleSeriesFolderName == "样例剧集")  // l10n-ignore
        #expect(FlayerRenderSurfaces.menuRecentNames.prefix(2) == ["Interstellar.2014.2160p.UHD.mkv", "海边的猫 第 03 集.mp4"])  // l10n-ignore
        #expect(FlayerRenderSurfaces.fixturePrompt == "雾港旅人、安娜·维特、北原灯塔、零号档案馆、7")  // l10n-ignore
        #expect(HomeMatchFixture.candidateRows[2].0 == "夜班医生")  // l10n-ignore
        #expect(AudioEffectFixtureSource.usbHeadset.name == "USB 耳机")  // l10n-ignore
        let film = FlayerRenderSurfaces.driveFilmDetails()
        #expect(film.genres.map(\.name) == ["剧情", "悬疑"] && film.directors.map(\.name) == ["沈知行"] && film.productionCountries.map(\.name) == ["挪威"])  // l10n-ignore
    }

    @Test func theLatinPromptHasTheLengthTheSurfaceNoteStates() {
        #expect(FlayerRenderSurfaces.fixturePrompt.count == 23)
        #expect(FlayerRenderSampleText.scoped(.latin) { FlayerRenderSurfaces.fixturePrompt.count } == 23)
    }
}
