import Foundation
import Testing
@testable import Flayer

/// Wraps the disk and counts what the probe asks, so the tests can state "no listing" and "no re-check".
private final class CountingFileSystem: ArtworkFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private let disk = DiskArtworkFileSystem()
    private var infoCalls: [String] = []
    private var directoryCalls: [String] = []
    var infoCount: Int { lock.lock(); defer { lock.unlock() }; return infoCalls.count }
    var directoryCount: Int { lock.lock(); defer { lock.unlock() }; return directoryCalls.count }
    var askedPaths: [String] { lock.lock(); defer { lock.unlock() }; return infoCalls }
    func reset() { lock.lock(); infoCalls = []; directoryCalls = []; lock.unlock() }
    func info(at url: URL) -> ArtworkFileInfo? { lock.lock(); infoCalls.append(url.path); lock.unlock(); return disk.info(at: url) }
    func directoryModified(at url: URL) -> Date? { lock.lock(); directoryCalls.append(url.path); lock.unlock(); return disk.directoryModified(at: url) }
}

@Suite("Local artwork probe")
struct LocalArtworkProbeTests {
    private func touch(_ url: URL, bytes: Int = 8) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
    }

    private func bump(_ directory: URL, by seconds: Double = 30) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(seconds)], ofItemAtPath: directory.path)
    }

    private func parsed(_ video: URL) -> ParsedMediaTitle { MediaTitleParser.parse(url: video) }

    // MARK: Candidate lists (pure)

    @Test func filmListFollowsTheMergedOrderWithTheFiveExtensions() {
        let video = URL(fileURLWithPath: "/m/Silent Harbor (2014)/Silent Harbor (2014).mkv")
        let paths = LocalArtworkLayout.filmPoster(video: video).map { $0.lastPathComponent }
        #expect(paths.count == 7 * 5)
        #expect(Array(paths.prefix(5)) == ["Silent Harbor (2014)-poster.jpg", "Silent Harbor (2014)-poster.jpeg", "Silent Harbor (2014)-poster.png", "Silent Harbor (2014)-poster.webp", "Silent Harbor (2014)-poster.tbn"])
        let groups = stride(from: 0, to: paths.count, by: 5).map { String(paths[$0].dropLast(4)) }
        #expect(groups == ["Silent Harbor (2014)-poster", "Silent Harbor (2014)", "poster", "folder", "cover", "default", "movie"])
        #expect(LocalArtworkLayout.filmPoster(video: video).allSatisfy { $0.deletingLastPathComponent().path == "/m/Silent Harbor (2014)" }, "Never a parent folder for a film")
    }

    @Test func backdropAndEpisodeThumbLists() {
        let video = URL(fileURLWithPath: "/m/F/F.mkv")
        let backdrop = LocalArtworkLayout.filmBackdrop(video: video).map(\.lastPathComponent)
        #expect(stride(from: 0, to: backdrop.count, by: 5).map { String(backdrop[$0].dropLast(4)) } == ["F-landscape", "F-thumb", "F-fanart", "landscape", "thumb", "fanart", "backdrop", "background", "art"])
        let thumb = LocalArtworkLayout.episodeThumb(video: URL(fileURLWithPath: "/m/S/Season 1/S - 05.mkv")).map(\.path)
        #expect(thumb.first == "/m/S/Season 1/S - 05-thumb.jpg")
        #expect(thumb.contains("/m/S/Season 1/metadata/S - 05.jpg") && thumb.last == "/m/S/Season 1/S - 05.tbn")
    }

    @Test func seriesAndSeasonLists() {
        let episode = URL(fileURLWithPath: "/m/Show/Season 02/Show - 05.mkv")
        #expect(LocalArtworkLayout.seriesRoot(video: episode).path == "/m/Show")
        #expect(LocalArtworkLayout.seriesRoot(video: URL(fileURLWithPath: "/m/Show/Show - 05.mkv")).path == "/m/Show")
        #expect(LocalArtworkLayout.seriesRoot(video: URL(fileURLWithPath: "/m/Show/Specials/x.mkv")).path == "/m/Show")
        #expect(LocalArtworkLayout.seriesPoster(video: episode).prefix(2).map(\.path) == ["/m/Show/poster.jpg", "/m/Show/poster.jpeg"])
        let season = LocalArtworkLayout.seasonPoster(video: episode, season: 2).map { $0.path }
        #expect(season.first == "/m/Show/season02-poster.jpg")
        #expect(season.contains("/m/Show/season 2-poster.png") && season.contains("/m/Show/Season 02/season02.jpg") && season.contains("/m/Show/Season 02/Season02.jpg"))
        #expect(season.contains("/m/Show/Season 02/poster.png") && season.contains("/m/Show/Season 02/folder.tbn"))
        let specials = LocalArtworkLayout.seasonPoster(video: URL(fileURLWithPath: "/m/Show/Specials/x.mkv"), season: 0).map(\.path)
        #expect(specials.first == "/m/Show/season-specials-poster.jpg")
    }

    @Test func episodesGetSeriesThenSeasonArtworkAndFilmsOnlyTheirOwnFolder() {
        let episode = URL(fileURLWithPath: "/m/Show/Season 02/Show - 05.mkv")
        let list = LocalArtworkLayout.candidates(video: episode, parsed: MediaTitleParser.parse(url: episode), role: .poster).map(\.path)
        let seriesIndex = list.firstIndex(of: "/m/Show/poster.jpg")!
        let seasonIndex = list.firstIndex(of: "/m/Show/season02-poster.jpg")!
        #expect(seriesIndex < seasonIndex)
        #expect(Set(list).count == list.count, "no duplicates")
        let film = URL(fileURLWithPath: "/m/Films/Silent Harbor (2014)/movie.mkv")
        #expect(LocalArtworkLayout.candidates(video: film, parsed: MediaTitleParser.parse(url: film), role: .poster).allSatisfy { $0.path.hasPrefix("/m/Films/Silent Harbor (2014)/") })
    }

    // MARK: Disk behaviour

    @Test func firstExistingFileWinsInListOrder() async throws {
        let root = try ArtworkTestSupport.scratchFolder("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Silent Harbor (2014)", isDirectory: true)
        let video = folder.appendingPathComponent("Silent Harbor (2014).mkv")
        try touch(video)
        try touch(folder.appendingPathComponent("folder.jpg"))
        let probe = LocalArtworkProbe()
        #expect(await probe.lookup(for: video, parsed: parsed(video))?.url.lastPathComponent == "folder.jpg")
        try touch(folder.appendingPathComponent("poster.png"))
        try bump(folder)
        #expect(await probe.lookup(for: video, parsed: parsed(video))?.url.lastPathComponent == "poster.png", "poster beats folder")
        try touch(folder.appendingPathComponent("poster.jpg"))
        try bump(folder, by: 60)
        #expect(await probe.lookup(for: video, parsed: parsed(video))?.url.lastPathComponent == "poster.jpg", "jpg beats png")
        try touch(folder.appendingPathComponent("Silent Harbor (2014)-poster.tbn"))
        try bump(folder, by: 90)
        let best = await probe.lookup(for: video, parsed: parsed(video))
        #expect(best?.url.lastPathComponent == "Silent Harbor (2014)-poster.tbn", "the file named after the video beats the generic names")
        #expect(best?.size == 8)
    }

    @Test func seriesPosterBeatsSeasonPosterAndSpecialsWork() async throws {
        let root = try ArtworkTestSupport.scratchFolder("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let show = root.appendingPathComponent("Night Shift (2015)", isDirectory: true)
        let video = show.appendingPathComponent("Season 01/Night Shift - 05.mkv")
        try touch(video)
        try touch(show.appendingPathComponent("season01-poster.jpg"))
        let probe = LocalArtworkProbe()
        let info = parsed(video)
        #expect(info.kind == .episode && info.season == 1)
        #expect(await probe.lookup(for: video, parsed: info)?.url.lastPathComponent == "season01-poster.jpg", "only a season poster: used")
        try touch(show.appendingPathComponent("poster.jpg"))
        try bump(show)
        #expect(await probe.lookup(for: video, parsed: info)?.url.lastPathComponent == "poster.jpg", "the series poster wins")
        let special = show.appendingPathComponent("Specials/Making Of.mkv")
        try touch(special)
        try touch(show.appendingPathComponent("season-specials-poster.png"))
        try FileManager.default.removeItem(at: show.appendingPathComponent("poster.jpg"))
        try bump(show, by: 120)
        let specialInfo = parsed(special)
        #expect(specialInfo.season == 0)
        #expect(await probe.lookup(for: special, parsed: specialInfo)?.url.lastPathComponent == "season-specials-poster.png")
    }

    @Test func aMissIsRememberedUntilTheFolderChanges() async throws {
        let root = try ArtworkTestSupport.scratchFolder("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Quiet Orchard (2020)", isDirectory: true)
        let video = folder.appendingPathComponent("Quiet Orchard (2020).mkv")
        try touch(video)
        let counting = CountingFileSystem()
        let probe = LocalArtworkProbe(fileSystem: counting)
        #expect(await probe.lookup(for: video, parsed: parsed(video)) == nil)
        #expect(counting.infoCount == 35, "7 names times 5 extensions on the first look")
        counting.reset()
        for _ in 0..<5 { #expect(await probe.lookup(for: video, parsed: parsed(video)) == nil) }
        #expect(counting.infoCount == 0, "no file is checked again while the folder is unchanged")
        #expect(counting.directoryCount == 5, "one directory date per repeat")
        try touch(folder.appendingPathComponent("poster.jpg"))
        try bump(folder)
        counting.reset()
        #expect(await probe.lookup(for: video, parsed: parsed(video))?.url.lastPathComponent == "poster.jpg")
        #expect(counting.infoCount > 0, "a changed folder is looked at again")
        counting.reset()
        #expect(await probe.lookup(for: video, parsed: parsed(video))?.url.lastPathComponent == "poster.jpg")
        #expect(counting.infoCount == 0, "and a hit is cached too")
        // Removing the poster changes the folder date again.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("poster.jpg"))
        try bump(folder, by: 200)
        #expect(await probe.lookup(for: video, parsed: parsed(video)) == nil)
    }

    @Test func onlyExactPathsAreEverChecked() async throws {
        let root = try ArtworkTestSupport.scratchFolder("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("F (2001)", isDirectory: true)
        let video = folder.appendingPathComponent("F (2001).mkv")
        try touch(video)
        // Lots of unrelated files in the folder: they cost nothing.
        for index in 0..<300 { try touch(folder.appendingPathComponent("noise-\(index).jpg")) }
        let counting = CountingFileSystem()
        let probe = LocalArtworkProbe(fileSystem: counting)
        _ = await probe.lookup(for: video, parsed: parsed(video))
        let expected = Set(LocalArtworkLayout.filmPoster(video: video).map(\.path))
        #expect(Set(counting.askedPaths).isSubset(of: expected))
        #expect(counting.infoCount <= 35)
    }

    @Test func theProbeSourceNeverListsADirectory() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Flayer/Artwork/LocalArtworkProbe.swift"), encoding: .utf8)
        for forbidden in ["contentsOfDirectory", "enumerator(", "readdir", "scandir", "fts_open", "subpathsOfDirectory", "contentsOf:"] {
            #expect(!source.contains(forbidden), "\(forbidden) would be a directory listing")
        }
    }

    @Test func missingFoldersCostNoFileChecksAndRemoteURLsNothing() async throws {
        let counting = CountingFileSystem()
        let probe = LocalArtworkProbe(fileSystem: counting)
        let video = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/x/Film (2010).mkv")
        #expect(await probe.lookup(for: video, parsed: parsed(video)) == nil)
        #expect(counting.infoCount == 0)
        counting.reset()
        let remote = URL(string: "https://example.invalid/Film.mkv")!
        #expect(await probe.lookup(for: remote, parsed: ParsedMediaTitle()) == nil)
        #expect(counting.infoCount == 0 && counting.directoryCount == 0)
    }

    @Test func directoriesAndEmptyFilesNamedLikeArtworkAreIgnored() async throws {
        let root = try ArtworkTestSupport.scratchFolder("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("G (2002)", isDirectory: true)
        let video = folder.appendingPathComponent("G (2002).mkv")
        try touch(video)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("poster.jpg"), withIntermediateDirectories: true)
        try touch(folder.appendingPathComponent("folder.jpg"), bytes: 0)
        try touch(folder.appendingPathComponent("cover.png"), bytes: 5)
        let match = await LocalArtworkProbe().lookup(for: video, parsed: parsed(video))
        #expect(match?.url.lastPathComponent == "cover.png")
    }

    @Test func manyConcurrentLookupsAreSafe() async throws {
        let root = try ArtworkTestSupport.scratchFolder("probe")
        defer { try? FileManager.default.removeItem(at: root) }
        var videos: [URL] = []
        for index in 0..<40 {
            let folder = root.appendingPathComponent("Film \(index) (2001)", isDirectory: true)
            let video = folder.appendingPathComponent("Film \(index) (2001).mkv")
            try touch(video)
            if index % 2 == 0 { try touch(folder.appendingPathComponent("poster.jpg")) }
            videos.append(video)
        }
        let probe = LocalArtworkProbe()
        let results = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, video) in videos.enumerated() { group.addTask { (index, await probe.lookup(for: video, parsed: MediaTitleParser.parse(url: video)) != nil) } }
            var collected: [Int: Bool] = [:]
            for await (index, hit) in group { collected[index] = hit }
            return collected
        }
        for index in 0..<40 { #expect(results[index] == (index % 2 == 0)) }
    }
}
