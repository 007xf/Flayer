import Foundation
import Testing
@testable import Flayer

@Suite("NFO reading")
struct NFOReaderTests {
    private func nfo(_ body: String) -> Data { Data(body.utf8) }

    @Test func movieFieldsAndIds() throws {
        let data = nfo("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <movie><title>Silent Harbor</title><originaltitle>Hafen der Stille</originaltitle><year>2014</year>
        <uniqueid type="tmdb" default="true">12345</uniqueid><uniqueid type="imdb">tt0123456</uniqueid>
        <actor><name>Nobody</name><title>Not the title</title></actor></movie>
        """)
        let result = try #require(NFOReader.parse(data: data))
        #expect(result.root == .movie)
        #expect(result.title == "Silent Harbor" && result.originalTitle == "Hafen der Stille" && result.year == 2014)
        #expect(result.providerIDs == ["tmdb": "12345", "imdb": "tt0123456"])
    }

    @Test func seriesAndEpisodeFields() throws {
        let show = try #require(NFOReader.parse(data: nfo("<tvshow><title>Night Shift</title><premiered>2015-03-01</premiered><tvdbid>777</tvdbid></tvshow>")))
        #expect(show.root == .tvshow && show.title == "Night Shift" && show.year == 2015 && show.providerIDs["tvdb"] == "777")
        let episode = try #require(NFOReader.parse(data: nfo("<episodedetails><title>The Long Wait</title><showtitle>Night Shift</showtitle><season>1</season><episode>5</episode></episodedetails>")))
        #expect(episode.root == .episode && episode.showTitle == "Night Shift" && episode.season == 1 && episode.episode == 5)
    }

    @Test func legacyIdAndPastedAddress() throws {
        let legacy = try #require(NFOReader.parse(data: nfo("<movie><title>X Y</title><id>tt7654321</id></movie>")))
        #expect(legacy.providerIDs == ["imdb": "tt7654321"])
        let address = try #require(NFOReader.parse(data: nfo("https://www.themoviedb.org/movie/4242-some-name\n")))
        #expect(address.providerIDs == ["tmdb": "4242"] && address.title == nil)
    }

    @Test func malformedInputKeepsWhatWasReadOrGivesNothing() throws {
        let truncated = try #require(NFOReader.parse(data: nfo("<movie><title>Silent Harbor</title><year>20")))
        #expect(truncated.title == "Silent Harbor")
        #expect(NFOReader.parse(data: nfo("<movie><title>Unclosed")) == nil)
        #expect(NFOReader.parse(data: nfo("not xml at all \u{0}\u{1}\u{2}")) == nil)
        #expect(NFOReader.parse(data: Data()) == nil)
        #expect(NFOReader.parse(data: Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })) == nil)
        #expect(NFOReader.parse(data: nfo("<movie><year>99999</year><title>   </title></movie>")) == nil)
        #expect(NFOReader.parse(data: nfo("<html><title>Page</title></html>")) == nil, "Only Kodi roots are read")
    }

    @Test func externalEntitiesAreNeverResolved() throws {
        let folder = try ArtworkTestSupport.scratchFolder("nfo")
        defer { try? FileManager.default.removeItem(at: folder) }
        let secret = folder.appendingPathComponent("secret.txt")
        try "TOP-SECRET-TOKEN".write(to: secret, atomically: true, encoding: .utf8)
        let hostile = """
        <?xml version="1.0"?><!DOCTYPE movie [<!ENTITY leak SYSTEM "\(secret.absoluteString)">]>
        <movie><title>&leak;</title><year>2014</year></movie>
        """
        let file = folder.appendingPathComponent("hostile.nfo")
        try hostile.write(to: file, atomically: true, encoding: .utf8)
        let result = NFOReader.read(at: file)
        #expect(result?.title?.contains("TOP-SECRET") != true)
        #expect(result == nil, "A document that declares entities is refused")
        let laughs = "<?xml version=\"1.0\"?><!DOCTYPE lolz [<!ENTITY lol \"lol\"><!ENTITY lol2 \"&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;\">]><movie><title>&lol2;</title></movie>"
        let started = Date()
        #expect(NFOReader.parse(data: nfo(laughs)) == nil)
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test func sizeCapAndNonRegularFiles() throws {
        let folder = try ArtworkTestSupport.scratchFolder("nfo")
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = folder.appendingPathComponent("big.nfo")
        try (nfo("<movie><title>Big</title>") + Data(repeating: 0x20, count: NFOReader.maximumBytes + 10) + nfo("</movie>")).write(to: big)
        #expect(NFOReader.read(at: big) == nil)
        #expect(NFOReader.read(at: folder) == nil, "A directory is not an nfo")
        #expect(NFOReader.read(at: folder.appendingPathComponent("missing.nfo")) == nil)
        #expect(NFOReader.read(at: URL(string: "https://example.invalid/a.nfo")!) == nil)
        let ok = folder.appendingPathComponent("ok.nfo")
        try "<movie><title>Fine</title></movie>".write(to: ok, atomically: true, encoding: .utf8)
        #expect(NFOReader.read(at: ok)?.title == "Fine")
    }

    @Test func nfoOverridesTheParsedNameForFilmsAndSeries() throws {
        let folder = try ArtworkTestSupport.scratchFolder("nfo")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Film: <stem>.nfo beside the file.
        let film = folder.appendingPathComponent("Silent.Harbor.2014.1080p.mkv")
        try "<movie><title>Silent Harbor: Restored</title><year>2015</year><uniqueid type=\"tmdb\">99</uniqueid></movie>"
            .write(to: folder.appendingPathComponent("Silent.Harbor.2014.1080p.nfo"), atomically: true, encoding: .utf8)
        let parsedFilm = NFOReader.apply(to: MediaTitleParser.parse(url: film), videoURL: film)
        #expect(parsedFilm.title == "Silent Harbor: Restored" && parsedFilm.year == 2015 && parsedFilm.providerIDs["tmdb"] == "99")
        // Series: tvshow.nfo two levels up beats the file name; the episode keeps its own numbers.
        let show = folder.appendingPathComponent("Nacht", isDirectory: true)
        let season = show.appendingPathComponent("Season 01", isDirectory: true)
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        try "<tvshow><title>Night Shift</title><year>2015</year></tvshow>".write(to: show.appendingPathComponent("tvshow.nfo"), atomically: true, encoding: .utf8)
        let episode = season.appendingPathComponent("E05.mkv")
        let parsedEpisode = NFOReader.apply(to: MediaTitleParser.parse(url: episode), videoURL: episode)
        #expect(parsedEpisode.title == "Night Shift" && parsedEpisode.year == 2015 && parsedEpisode.season == 1 && parsedEpisode.episode == 5)
        #expect(parsedEpisode.titleKey == "nightshift|2015")
    }

    @Test func candidatePathsAreExactAndFew() {
        let paths = NFOReader.candidatePaths(forVideo: URL(fileURLWithPath: "/media/Show/Season 01/Show - 05.mkv")).map(\.path)
        #expect(paths == ["/media/Show/Season 01/Show - 05.nfo", "/media/Show/Season 01/movie.nfo", "/media/Show/Season 01/tvshow.nfo",
                          "/media/Show/tvshow.nfo", "/media/tvshow.nfo"])
    }
}
