import AppKit
import Foundation
import Testing
@testable import Flayer

/// Rows and libraries for the home-screen tests. Every title is invented; the files do not exist (the builders are given an
/// existence check that says yes).
enum HomeFixtures {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    static func url(_ name: String, folder: String = "/Volumes/Shelf/Library") -> URL {
        URL(fileURLWithPath: folder).appendingPathComponent(name)
    }

    /// `daysAgo` orders the rows: a smaller number is a more recent play.
    static func row(_ id: Int64, _ name: String, daysAgo: Double, duration: Double = 3000, position: Double = 0, watched: Bool = false,
                    folder: String = "/Volumes/Shelf/Library", identity: HomeIdentity? = nil) -> HomeMediaRow {
        HomeMediaRow(mediaID: id, url: url(name, folder: folder), libraryTitle: (name as NSString).deletingPathExtension, duration: duration,
                     lastPlayed: epoch.addingTimeInterval(-daysAgo * 86_400), resumePosition: position, watched: watched, identity: identity)
    }

    /// Everything exists, nothing remote is a title.
    static let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })

    /// Rows must be most recent first, as the reader returns them.
    static func model(_ rows: [HomeMediaRow]) -> HomeModel {
        builder.build(rows: rows.sorted { $0.lastPlayed > $1.lastPlayed })
    }

    static func title(_ name: String, position: Double = 0, watched: Bool = false, duration: Double = 3000) -> HomeTitle {
        model([row(1, name, daysAgo: 1, duration: duration, position: position, watched: watched)]).allTitles[0]
    }
}

/// A library in a scratch folder whose played rows are written straight into the media table.
@MainActor
struct HomeLibraryRig {
    let root: URL
    let library: MediaLibrary

    init(label: String = "home", reopeningFixtureRoot: URL? = nil) throws {
        root = try reopeningFixtureRoot ?? ArtworkTestSupport.scratchFolder(label)
        library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
    }

    func finish() {
        library.close()
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func insert(_ name: String, daysAgo: Double, duration: Double = 3000, position: Double = 0, watched: Bool = false, folder: String? = nil) throws -> (id: Int64, url: URL) {
        let directory = folder.map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("media", isDirectory: true)
        let url = directory.appendingPathComponent(name)
        let database = try #require(library.database)
        let played = HomeFixtures.epoch.addingTimeInterval(-daysAgo * 86_400).timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
            VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, 1, ?, ?, ?)
            """, [.text(url.path), .text((name as NSString).deletingPathExtension), .real(played), .real(played), .real(played), .real(duration), .real(position), .integer(watched ? 1 : 0)])
        return (database.lastInsertRowID, url)
    }
}

/// Reads the updates of one title into a list, the way a tile does from `.task`.
@MainActor
final class UpdateCollector {
    private(set) var updates: [PosterUpdate] = []
    private var task: Task<Void, Never>?

    init(_ store: FlayerPosterStore, _ title: HomeTitle, width: Int = 150) {
        let stream = store.updates(for: title, pixelWidth: width)
        task = Task { @MainActor [weak self] in
            for await update in stream { self?.updates.append(update) }
        }
    }

    func cancel() { task?.cancel() }
    func finish() async { task?.cancel(); await task?.value }
}

/// Polls until the condition holds. It counts polls, not wall-clock time: when another test keeps the main actor busy for minutes the
/// condition cannot change either, and a deadline in seconds would run out without the code under test having had a turn.
@MainActor
func wait(_ seconds: Double = 30, until condition: () -> Bool) async -> Bool {
    for _ in 0..<Int(seconds * 100) {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}
