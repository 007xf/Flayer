import Foundation
import Testing
@testable import Flayer

struct RemoteSubtitleRankingTests {
    @Test func localAndRemoteUseTheSameScoresForMatchingNames() {
        let names = ["Ep 2.srt", "Ep 2.zh-Hant.srt", "ep 2.eng.ass", "Ep 2.en.txt", "Ep 20.srt", "Ep 2 (1).srt", "Other Ep 2.srt"]
        let directory = URL(string: "https://dav.example.com/Movies/Subs/")!
        let remote = SubtitleLocator.rankedCandidates(forBase: "Ep 2", among: names.map { directory.appendingPathComponent($0) },
                                                      preferredLanguages: ["zh-TW"], interfaceLanguage: "zh-Hant")
        let local = SubtitleLocator.rankedCandidates(forBase: "Ep 2", among: names.map { URL(fileURLWithPath: "/Movies/Subs/" + $0) },
                                                     preferredLanguages: ["zh-TW"], interfaceLanguage: "zh-Hant")
        #expect(remote.map(\.url.lastPathComponent) == ["Ep 2.zh-Hant.srt", "Ep 2.srt", "ep 2.eng.ass"])
        #expect(remote.map(\.language) == ["zh", nil, "en"])
        #expect(remote.map(\.score) == [115, 100, 90])
        #expect(local.map(\.score) == remote.map(\.score))
        #expect(local.map(\.url.lastPathComponent) == remote.map(\.url.lastPathComponent))
    }

    @Test func discoveryFallsBackAndKeepsAtMostFourRankedDownloads() async {
        let source = Self.source()
        let drive = SidecarDrive(source: source, names: [
            "Film.ja.srt", "Film.zh.srt", "Film.srt", "Film.en.srt", "Film2.srt", "Film.ko.ass", "Film.fr.srt"
        ]) { entry in
            if entry.name == "Film.en.srt" { throw URLError(.resourceUnavailable) }
            return URL(fileURLWithPath: "/unused/" + entry.name)
        }
        let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["en"])
        #expect(results.map(\.url.lastPathComponent) == ["Film.srt", "Film.fr.srt", "Film.ja.srt", "Film.ko.ass"])
        #expect(results.map(\.language) == [nil, "fr", "ja", "ko"])
        #expect(drive.attempts == ["Film.en.srt", "Film.srt", "Film.fr.srt", "Film.ja.srt", "Film.ko.ass"])
    }

    @Test func driveDiscoveryDoesNotDownloadDifferentlyNamedSidecars() async {
        let source = Self.source(stem: "Show.S01E02.WEB")
        let names = ["Show.S01E02.GroupB.chs.srt", "Show.S01E20.GroupB.chs.srt", "Other.S01E02.GroupB.chs.srt"]
        let drive = SidecarDrive(source: source, names: names) { entry in
            FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
        }
        let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
        #expect(results.isEmpty)
        #expect(drive.attempts.isEmpty)
    }

    @Test func driveEpisodeMarkersDoNotBridgeDifferentStems() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for (videoStem, subtitle) in SubtitleLocatorTests.episodeMarkerPairs {
            let source = Self.source(stem: videoStem)
            let drive = SidecarDrive(source: source, names: [subtitle]) { entry in
                folder.appendingPathComponent(entry.name)
            }
            let matches = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
            #expect(matches.isEmpty, "\(videoStem), \(subtitle)")
            #expect(drive.attempts.isEmpty, "\(videoStem), \(subtitle)")
        }
    }

    @Test(arguments: SubtitleLocatorTests.specialKinds)
    func driveSpecialsAlsoRequireTheVideoStem(_ kind: String) async {
        let source = Self.source(stem: "Show \(kind) 01.WEB")
        let drive = SidecarDrive(source: source, names: SubtitleLocatorTests.differentlyNamedSpecialSubtitles(kind)) { entry in
            FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
        }
        let matches = await DriveSidecarDiscovery.find(source, using: drive, languages: ["en"], interfaceLanguage: "en")
        #expect(matches.isEmpty)
        #expect(drive.attempts.isEmpty)
    }

    @Test func partialDriveSeriesNamesDoNotMatch() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for fixture in differentSidecarSeries {
            for (videoStem, subtitleStem) in [(fixture.first, fixture.second), (fixture.second, fixture.first)] {
                let source = Self.source(stem: videoStem)
                let subtitle = "\(subtitleStem).\(fixture.languageTag).ass"
                let drive = SidecarDrive(source: source, names: [subtitle]) { entry in
                    folder.appendingPathComponent(entry.name)
                }
                let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
                #expect(results.isEmpty, "\(videoStem), \(subtitle)")
                #expect(drive.attempts.isEmpty, "\(videoStem), \(subtitle)")
            }
        }
    }

    @Test(arguments: SidecarNameFixture.review + SidecarNameFixture.additional)
    func driveReviewCasesRequireTheVideoStemAndRecognizedTags(_ fixture: SidecarNameFixture) async {
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for (videoStem, subtitleStem, shouldMatch) in fixture.directions {
            let source = Self.source(stem: videoStem)
            let subtitle = "\(subtitleStem).chs.ass"
            let drive = SidecarDrive(source: source, names: [subtitle]) { entry in
                downloads.appendingPathComponent(entry.name)
            }
            let expected = shouldMatch ? [subtitle] : []
            let matches = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
            #expect(matches.map(\.url.lastPathComponent) == expected, "\(videoStem) / \(subtitle)")
            #expect(drive.attempts == expected, "\(videoStem) / \(subtitle)")
        }
    }

    @Test func longDriveNamesRequireTheCompleteStem() async {
        let sharedPrefix = "Show E01 " + String(repeating: "A", count: 503)
        let stem = sharedPrefix + " First"
        let source = Self.source(stem: stem)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let subtitle = sharedPrefix + " Second.chs.ass"
        // The file name exceeds the local filesystem limit, so check its local URL without creating it.
        let local = SubtitleLocator.rankedCandidates(forBase: stem, among: [folder.appendingPathComponent(subtitle)])
        #expect(local.isEmpty)
        let drive = SidecarDrive(source: source, names: [subtitle]) { entry in
            folder.appendingPathComponent(entry.name)
        }
        let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
        #expect(results.isEmpty)
        #expect(drive.attempts.isEmpty)
    }

    @Test func driveCompanionSidecarsStayWithTheirOwnSeasons() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let seasonOne = "Show - 01.chs.ass"
        let seasonTwo = "Show 2 - 01.chs.ass"
        let doubled = "Show - 01.sc.srt.txt"
        let seasons = [seasonTwo, seasonOne]
        let mixed = seasons + ["Show - 10.chs.ass", doubled]
        let cases = [
            ("Show - 01", seasons, [seasonOne]),
            ("Show 2 - 01", seasons, [seasonTwo]),
            ("Show - 01", mixed, [seasonOne, doubled]),
            ("Show 2 - 01", mixed, [seasonTwo])
        ]
        for (stem, listed, expected) in cases {
            let source = Self.source(stem: stem)
            let drive = SidecarDrive(source: source, names: listed, companionFolder: "Subs") { entry in
                folder.appendingPathComponent(entry.name)
            }
            let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
            #expect(results.map(\.url.lastPathComponent) == expected, "\(stem), \(listed)")
            #expect(drive.attempts == expected, "\(stem), \(listed)")
        }
    }

    @Test func driveDiscoveryRejectsOtherEpisodeSpellings() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cases = [
            ("Some Show EP02", "[Grp][Some Show][02].sc.ass"),
            ("It.E02", "It.[02].chs.ass"),
            ("Some Show EP02", "Some Show 第02集.tc.ass")
        ]
        for (stem, subtitle) in cases {
            let source = Self.source(stem: stem)
            let drive = SidecarDrive(source: source, names: [subtitle]) { entry in
                folder.appendingPathComponent(entry.name)
            }
            let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "en")
            #expect(results.isEmpty, "\(stem), \(subtitle)")
            #expect(drive.attempts.isEmpty, "\(stem), \(subtitle)")
        }
    }

    @Test(arguments: [true, false])
    func aFullSubtitleGetsASlotWhenForcedTracksReachTheDiscoveryCaps(_ forcedDownloadsSucceed: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = Self.source()
        let forcedNames = (1...DriveSidecarDiscovery.maximumAttempts).map { "Film.sc.forced.track\($0).srt" }
        let fullName = "Film.en.srt"
        let drive = SidecarDrive(source: source, names: forcedNames + [fullName]) { entry in
            if entry.name != fullName, !forcedDownloadsSucceed { throw URLError(.resourceUnavailable) }
            let folder = directory.appendingPathComponent(entry.name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(entry.name)
            try Data().write(to: file)
            return file
        }
        let ranked = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh", "en"], interfaceLanguage: "en")
        let forcedCount = forcedDownloadsSucceed ? DriveSidecarDiscovery.maximumSubtitles - 1 : 0
        #expect(ranked.map(\.url.lastPathComponent) == Array(forcedNames.prefix(forcedCount)) + [fullName])
        let forcedAttempts = forcedDownloadsSucceed ? DriveSidecarDiscovery.maximumSubtitles : DriveSidecarDiscovery.maximumAttempts - 1
        #expect(drive.attempts == Array(forcedNames.prefix(forcedAttempts)) + [fullName])
    }

    @Test func cancellingDiscoveryRemovesCompletedDownloads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("Film.srt")
        let second = directory.appendingPathComponent("Film.en.srt")
        try Data().write(to: first)
        let started = AsyncStream<Void>.makeStream()
        let pending = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish(); pending.continuation.finish() }
        let source = Self.source()
        let drive = SidecarDrive(source: source, names: [first.lastPathComponent, second.lastPathComponent]) { entry in
            guard entry.name == second.lastPathComponent else { return first }
            started.continuation.yield()
            var iterator = pending.stream.makeAsyncIterator()
            _ = await iterator.next()
            // Also exercise a download completion that races with cancellation.
            try Data().write(to: second)
            return second
        }
        let task = Task { await DriveSidecarDiscovery.find(source, using: drive, languages: []) }
        var signal = started.stream.makeAsyncIterator()
        _ = await signal.next()
        task.cancel()
        #expect(await task.value.isEmpty)
        #expect(drive.attempts == [first.lastPathComponent, second.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: second.path))
    }

    @Test func totalDownloadAttemptsAreCappedWhenEveryDownloadFails() async {
        let source = Self.source()
        let codes = ["en", "ja", "zh", "ko", "fr", "de", "es", "ru", "it", "pt", "ar", "tr"]
        let drive = SidecarDrive(source: source, names: codes.map { "Film.\($0).srt" }) { _ in throw URLError(.resourceUnavailable) }
        let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["en"])
        #expect(results.isEmpty)
        #expect(drive.attempts.count == DriveSidecarDiscovery.maximumAttempts)
    }

    @Test func discardRemovesTheDownloadFolderOnlyWhenNothingElseIsInIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let alone = root.appendingPathComponent("one", isDirectory: true)
        let shared = root.appendingPathComponent("two", isDirectory: true)
        for folder in [alone, shared] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let subtitle = alone.appendingPathComponent("Film.srt"), kept = shared.appendingPathComponent("Film.srt")
        try Data().write(to: subtitle)
        try Data().write(to: kept)
        try Data().write(to: shared.appendingPathComponent("other.txt"))
        DriveSidecarDiscovery.discard([.init(url: subtitle, language: nil), .init(url: kept, language: nil)])
        #expect(!FileManager.default.fileExists(atPath: alone.path))
        #expect(!FileManager.default.fileExists(atPath: kept.path))
        #expect(FileManager.default.fileExists(atPath: shared.appendingPathComponent("other.txt").path))
    }

    @Test func driveDiscoveryAssignsSubtitlesToTheMostSpecificSiblingVideo() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

        // Review folder 1: The Office S01E01 + [UK]
        let officeVideos = ["The Office S01E01.mkv", "The Office S01E01 [UK].mkv"]
        let officeSubs = ["The Office S01E01.en.srt", "The Office S01E01 [UK].en.srt"]
        for (stem, expected) in [("The Office S01E01", ["The Office S01E01.en.srt"]),
                                 ("The Office S01E01 [UK]", ["The Office S01E01 [UK].en.srt"])] {
            let source = Self.source(stem: stem)
            let drive = SidecarDrive(source: source, names: officeSubs, siblingVideos: officeVideos) { entry in
                folder.appendingPathComponent(entry.name)
            }
            let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["en"], interfaceLanguage: "en")
            #expect(results.map(\.url.lastPathComponent) == expected, "\(stem)")
            #expect(drive.attempts == expected, "\(stem)")
        }

        // Review folder 2: News + [20190102]
        let newsVideos = ["News.mkv", "News [20190102].mkv"]
        let newsSubs = ["News [20190102].srt"]
        for (stem, expected) in [("News", [] as [String]), ("News [20190102]", ["News [20190102].srt"])] {
            let source = Self.source(stem: stem)
            let drive = SidecarDrive(source: source, names: newsSubs, siblingVideos: newsVideos) { entry in
                folder.appendingPathComponent(entry.name)
            }
            let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["en"], interfaceLanguage: "en")
            #expect(results.map(\.url.lastPathComponent) == expected, "\(stem)")
            #expect(drive.attempts == expected, "\(stem)")
        }

        // Sibling shapes in parent and in companion Subs/ folder
        for suffix in [" (Korean)", " [JP]", " [4K]", " [Kai Subs]"] {
            let baseStem = "Show S01E01"
            let longerStem = baseStem + suffix
            let videos = ["\(baseStem).mkv", "\(longerStem).mkv"]
            let subs = ["\(baseStem).en.srt", "\(longerStem).en.srt", "\(longerStem).srt"]
            for companion in [nil, "Subs"] as [String?] {
                let baseSource = Self.source(stem: baseStem)
                let baseDrive = SidecarDrive(source: baseSource, names: subs, companionFolder: companion,
                                             siblingVideos: videos) { folder.appendingPathComponent($0.name) }
                let baseResults = await DriveSidecarDiscovery.find(baseSource, using: baseDrive, languages: ["en"], interfaceLanguage: "en")
                #expect(baseResults.map(\.url.lastPathComponent) == ["\(baseStem).en.srt"], "\(suffix) \(companion ?? "")")
                #expect(baseDrive.attempts == ["\(baseStem).en.srt"], "\(suffix) \(companion ?? "")")

                let longerSource = Self.source(stem: longerStem)
                let longerDrive = SidecarDrive(source: longerSource, names: subs, companionFolder: companion,
                                               siblingVideos: videos) { folder.appendingPathComponent($0.name) }
                let longerResults = await DriveSidecarDiscovery.find(longerSource, using: longerDrive, languages: ["en"], interfaceLanguage: "en")
                #expect(longerResults.map(\.url.lastPathComponent) == ["\(longerStem).en.srt", "\(longerStem).srt"],
                        "\(suffix) \(companion ?? "")")
                #expect(longerDrive.attempts == ["\(longerStem).en.srt", "\(longerStem).srt"],
                        "\(suffix) \(companion ?? "")")
            }
        }

        // Reverse case: only V has subtitles, longer sibling has none
        let reverseSource = Self.source(stem: "The Office S01E01")
        let reverseDrive = SidecarDrive(source: reverseSource, names: ["The Office S01E01.en.srt"],
                                        siblingVideos: officeVideos) { folder.appendingPathComponent($0.name) }
        let reverseResults = await DriveSidecarDiscovery.find(reverseSource, using: reverseDrive, languages: ["en"], interfaceLanguage: "en")
        #expect(reverseResults.map(\.url.lastPathComponent) == ["The Office S01E01.en.srt"])
        #expect(reverseDrive.attempts == ["The Office S01E01.en.srt"])

        // Three nested names: V, V [4K], V [4K][UK]
        let nestedVideos = ["Show.mkv", "Show [4K].mkv", "Show [4K][UK].mkv"]
        let nestedSubs = ["Show.en.srt", "Show [4K].en.srt", "Show [4K][UK].en.srt"]
        for (stem, expected) in [("Show", ["Show.en.srt"]),
                                 ("Show [4K]", ["Show [4K].en.srt"]),
                                 ("Show [4K][UK]", ["Show [4K][UK].en.srt"])] {
            let source = Self.source(stem: stem)
            let drive = SidecarDrive(source: source, names: nestedSubs, siblingVideos: nestedVideos) {
                folder.appendingPathComponent($0.name)
            }
            let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["en"], interfaceLanguage: "en")
            #expect(results.map(\.url.lastPathComponent) == expected, "\(stem)")
            #expect(drive.attempts == expected, "\(stem)")
        }

        // Non-video sibling (.nfo, .mp3) does not take subtitles away
        let nonVideoSource = Self.source(stem: "The Office S01E01")
        let nonVideoDrive = SidecarDrive(source: nonVideoSource, names: ["The Office S01E01 [UK].en.srt"],
                                         siblingVideos: ["The Office S01E01.mkv", "The Office S01E01 [UK].nfo", "The Office S01E01 [UK].mp3"]) {
            folder.appendingPathComponent($0.name)
        }
        let nonVideoResults = await DriveSidecarDiscovery.find(nonVideoSource, using: nonVideoDrive, languages: ["en"], interfaceLanguage: "en")
        #expect(nonVideoResults.map(\.url.lastPathComponent) == ["The Office S01E01 [UK].en.srt"])
        #expect(nonVideoDrive.attempts == ["The Office S01E01 [UK].en.srt"])

        // Owner's 12-episode layout on drive remains unchanged
        let stems = (1...12).map { episode in
            "[Group][Title][\(String(format: "%02d", episode))][1080P][BDRip][HEVC-10bit][FLAC]"
        }
        let seasonVideos = stems.map { "\($0).mkv" }
        let seasonSubs = stems.flatMap { ["\($0).sc.srt.txt", "\($0).tc.srt.txt"] }
        for stem in stems {
            let source = Self.source(stem: stem)
            let drive = SidecarDrive(source: source, names: seasonSubs, siblingVideos: seasonVideos) {
                folder.appendingPathComponent($0.name)
            }
            let results = await DriveSidecarDiscovery.find(source, using: drive, languages: ["zh"], interfaceLanguage: "zh-Hans")
            let expected = ["\(stem).sc.srt.txt", "\(stem).tc.srt.txt"]
            #expect(results.map(\.url.lastPathComponent) == expected, "\(stem)")
            #expect(drive.attempts == expected, "\(stem)")
        }
    }

    private static func source(stem: String = "Film") -> MediaSource {
        let folder = URL(string: "https://dav.example.com/Movies/")!
        var source = MediaSource(url: folder.appendingPathComponent("\(stem).mkv"), kind: .url)
        source.driveID = "example"
        return source
    }
}

final class SidecarDrive: RemoteDriveResolving, @unchecked Sendable {
    private let entries: [NetworkShareEntry]
    private let videos: [URL]
    private let download: @Sendable (NetworkShareEntry) async throws -> URL
    private let lock = NSLock()
    private var attempted: [String] = []

    init(source: MediaSource, names: [String], companionFolder: String? = nil, siblingVideos: [String] = [],
         download: @escaping @Sendable (NetworkShareEntry) async throws -> URL) {
        let mediaFolder = source.url.deletingLastPathComponent()
        let parent = companionFolder.map { mediaFolder.appendingPathComponent($0, isDirectory: true) } ?? mediaFolder
        entries = names.map { NetworkShareEntry(url: parent.appendingPathComponent($0), name: $0, kind: .subtitle, size: nil, modified: nil) }
        videos = siblingVideos.map { mediaFolder.appendingPathComponent($0) }
        self.download = download
    }

    var attempts: [String] { lock.withLock { attempted } }

    func owns(_ url: URL) -> Bool { true }
    func driveID(of url: URL) -> String? { "example" }
    func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] { entries }
    func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        RemoteDriveSidecarListing(subtitles: entries, videos: videos)
    }
    func downloadSubtitle(_ entry: NetworkShareEntry, for source: MediaSource) async throws -> URL {
        lock.withLock { attempted.append(entry.name) }
        return try await download(entry)
    }
}
