import Foundation
import Testing
@testable import Flayer

@Suite("Flayer persistence privacy", .serialized)
struct MediaPersistenceTests {
    @Test func driveResumeKeepsTheProviderIdentity() throws {
        let url = try #require(URL(string: "https://drive.example.invalid/dav/Movies/Episode%201.mkv"))
        var source = MediaSource(url: url, kind: .url, title: "Episode 1")
        source.driveID = "test-drive"
        source.headers = ["Authorization": "fixture-auth"]
        source.audioURL = URL(string: "https://cdn.example.invalid/audio?token=fixture-audio")
        let saved = try #require(MediaPersistence.resumeSource(source))
        #expect(saved.url == url && saved.driveID == source.driveID)
        #expect(saved.headers.isEmpty && saved.audioURL == nil)

        source.url = try #require(URL(string: url.absoluteString + "?token=fixture-drive"))
        #expect(MediaPersistence.resumeSource(source) == nil)
        source.url = url
        source.isLiveStream = true
        #expect(MediaPersistence.resumeSource(source) == nil)
    }

    @Test func webResumeUsesTheCanonicalPageAndKeepsContentSelectors() throws {
        let original = try #require(URL(string: "https://m.bilibili.com/video/BV1Ab4y1c7De?p=3&vd_source=fixture"))
        let source = MediaSource(url: original, kind: .url)
        let saved = try #require(MediaPersistence.resumeSource(source))
        #expect(saved.url.absoluteString == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=3")
        let otherPart = try #require(URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2"))
        #expect(MediaPersistence.canonicalWebVideoURL(otherPart) != saved.url)

        let watch = URL(string: "https://www.youtube.com/watch?v=abcdefghijk")!
        for url in ["https://youtu.be/abcdefghijk?si=fixture", "https://m.youtube.com/shorts/abcdefghijk",
                    "https://www.youtube-nocookie.com/embed/abcdefghijk"] {
            #expect(MediaPersistence.canonicalWebVideoURL(URL(string: url)!) == watch)
        }

        let page = try #require(URL(string: "https://EXAMPLE.invalid:443/watch?v=27&%75tm_source=fixture&fbclid=fixture#t=1"))
        let stable = try #require(MediaPersistence.resumeSource(.init(url: page, kind: .url), webVideoURL: page))
        #expect(stable.url.absoluteString == "https://example.invalid/watch?v=27")
        #expect(MediaPersistence.canonicalWebVideoURL(stable.url) == stable.url)
        let unknownQuery = try #require(URL(string: "https://example.invalid/watch?v=27&unknown=fixture-secret"))
        #expect(MediaPersistence.canonicalWebVideoURL(unknownQuery) == nil)
        let liveRoom = try #require(URL(string: "https://live.bilibili.com/42"))
        #expect(MediaPersistence.resumeSource(.init(url: liveRoom, kind: .url), webVideoURL: liveRoom) == nil)
    }

    @Test func directResumeIsStableAcrossRecognizedSignaturesAndDeclinesAmbiguousAddresses() throws {
        let expected = try #require(URL(string: "https://example.invalid/movies/episode.mp4"))
        var state: UInt64 = 0xaee742d1
        for _ in 0..<128 {
            state = state &* 6364136223846793005 &+ 1
            var components = try #require(URLComponents(url: expected, resolvingAgainstBaseURL: false))
            components.user = "fixture-user"
            components.password = "fixture-pass-\(state)"
            let query = [URLQueryItem(name: "X-Amz-Signature", value: "fixture-sign-\(state)"),
                         URLQueryItem(name: "X-Amz-Credential", value: "fixture-account-\(state)"),
                         URLQueryItem(name: "X-Amz-Expires", value: "600"),
                         URLQueryItem(name: "utm_medium", value: "fixture-tracking")]
            components.queryItems = state.isMultiple(of: 2) ? query : Array(query.reversed())
            let url = try #require(components.url)
            let saved = MediaPersistence.resumeSource(.init(url: url, kind: .url))
            #expect(saved?.url == expected, "seed 0xaee742d1, state \(state)")
        }
        for path in ["/stream.mp4?token=fixture-only-identity", "/auth/fixture-private/episode.mp4",
                     "/movies/episode.mp4?ticket=fixture-unclassified", "/movies/episode.mp4?id=fixture-opaque"] {
            let url = try #require(URL(string: "https://example.invalid" + path))
            #expect(MediaPersistence.resumeSource(.init(url: url, kind: .url)) == nil)
        }
    }

    @MainActor @Test func networkResumeReopensFromTheHomeModelAndClearsWithHistory() throws {
        let root = try ArtworkTestSupport.scratchFolder("network-resume")
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: databaseURL)
        var drive = MediaSource(url: try #require(URL(string: "https://drive.example.invalid/dav/episode.mkv")), kind: .url)
        drive.driveID = "test-drive"
        let page = try #require(URL(string: "https://video.example.invalid/watch?v=19&token=fixture-sensitive"))
        var web = MediaSource(url: page, kind: .url, title: "fixture-sensitive")
        web.headers = ["Cookie": "fixture-sensitive", "Authorization": "fixture-sensitive"]
        let direct = MediaSource(url: try #require(URL(string: "https://cdn.example.invalid/movie.mp4?sig=fixture-sensitive")), kind: .url)
        let driveKey = try #require(MediaPersistence.resumeSource(drive))
        let webKey = try #require(MediaPersistence.resumeSource(web, webVideoURL: page))
        let directKey = try #require(MediaPersistence.resumeSource(direct))
        for (source, key, seconds) in [(drive, driveKey, 31.0), (web, webKey, 41.0), (direct, directKey, 51.0)] {
            library.notePlaybackOpened(source: source, resumeSource: key)
            library.saveResumePosition(source: key, seconds: seconds, duration: 180)
        }
        library.close()

        let reopened = MediaLibrary(databaseURL: databaseURL)
        defer { reopened.close() }
        #expect(reopened.resumePosition(for: driveKey) == 31)
        #expect(reopened.resumePosition(for: webKey) == 41)
        #expect(reopened.resumePosition(for: direct.url) == 51)
        #expect(reopened.history.count == 3)
        let reader = HomeLibraryReader(databaseURL: databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(acceptsRemote: { $0.host == "drive.example.invalid" })
        let model = builder.build(rows: reader.rows())
        let cards = [model.hero].compactMap { $0 } + model.continueWatching
        let resume = Dictionary(uniqueKeysWithValues: cards.compactMap { card in
            card.resumeStartTime.map { (card.resumeItem.url, $0) }
        })
        #expect(resume == [driveKey.url: 31, webKey.url: 41, directKey.url: 51])
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            #expect(try Data(contentsOf: file).range(of: Data("fixture-sensitive".utf8)) == nil)
        }

        let revision = reopened.historyRevision
        reopened.clearHistory()
        #expect(reopened.historyRevision == revision + 1)
        #expect(reopened.history.isEmpty)
        #expect([driveKey, webKey, directKey].allSatisfy { reopened.resumePosition(for: $0) == nil })
        #expect(builder.build(rows: reader.rows()).isEmpty)
    }

    @MainActor @Test func legacyAndCoordinatorStoresNeverWriteStreamCredentials() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPrivacy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var direct = MediaSource(url: URL(string: "https://cdn.example.com/live.flv?token=SECRET_TOKEN")!)
        direct.headers = ["Cookie": "SECRET_COOKIE"]; direct.audioURL = URL(string: "https://audio.example.com/?token=SECRET_AUDIO")
        var webpage = MediaSource(url: URL(string: "https://www.youtube.com/watch?v=abcdefghijk&token=SECRET_TOKEN")!)
        webpage.headers = direct.headers; webpage.referer = "SECRET_REFERER"; webpage.audioURL = direct.audioURL
        let playlistURL = root.appendingPathComponent("playlist.json")
        let playlist = PlaylistStore(fileURL: playlistURL)
        playlist.load(sources: [direct, webpage]); playlist.flush()
        let saved = try String(contentsOf: playlistURL, encoding: .utf8)
        #expect(!saved.contains("SECRET_"))
        let restored = PlaylistStore(fileURL: playlistURL)
        #expect(restored.items.count == 1)
        #expect(restored.items.first?.url.absoluteString == "https://www.youtube.com/watch?v=abcdefghijk")
        #expect(restored.items.first?.headers.isEmpty == true)
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        library.noteOpened(source: direct)
        #expect(library.history.isEmpty)
        #expect(library.addBookmark(url: direct.url, time: 10) == nil)
        library.noteOpened(source: webpage)
        #expect(library.history.count == 1)
        // Every regular file under the folder, including the ones in the folders the library keeps beside its database.
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []
        #expect(files.contains { $0.lastPathComponent == "library.sqlite" })
        for file in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let bytes = try Data(contentsOf: file)
            #expect(bytes.range(of: Data("SECRET_".utf8)) == nil)
        }
    }

    @MainActor @Test func mediaServerStreamsAreNeverPersisted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlayerPrivacy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var stream = MediaSource(url: URL(string: "http://nas.local:8096/Videos/abc/stream.mkv?static=true&playSessionId=SECRET_SESSION")!,
                                 kind: .virtual, title: "Movie")
        stream.headers = ["Authorization": "MediaBrowser Token=\"SECRET_TOKEN\""]
        stream.subtitleURL = root.appendingPathComponent("01.chi.srt")
        #expect(MediaPersistence.source(stream) == nil)
        let playlistURL = root.appendingPathComponent("playlist.json")
        let playlist = PlaylistStore(fileURL: playlistURL)
        playlist.load(sources: [stream].compactMap(MediaPersistence.source)); playlist.flush()
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        if let saved = MediaPersistence.source(stream) { library.noteOpened(source: saved) }
        #expect(library.history.isEmpty)
        library.close()
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where !file.hasDirectoryPath {
            let bytes = try Data(contentsOf: file)
            #expect(bytes.range(of: Data("SECRET_".utf8)) == nil)
            #expect(bytes.range(of: Data("stream.mkv".utf8)) == nil)
        }
    }
}
