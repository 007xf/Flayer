import Foundation
import Testing
@testable import Flayer

@Suite("Flayer persistence privacy", .serialized)
struct MediaPersistenceTests {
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
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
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
