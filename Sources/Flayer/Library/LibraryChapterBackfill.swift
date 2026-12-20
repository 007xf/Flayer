import AVFoundation
import Foundation

/// The migration creates no work. A scan, a local series page or a successful open
/// can enqueue missing facts without waiting for media I/O. One reader per library.
@MainActor
final class LibraryChapterBackfill {
    private var pending: [Int64] = []
    private var worker: Task<Void, Never>?
    private static let limit = 64

    func enqueue(mediaID: Int64, in library: MediaLibrary) {
        guard mediaID > 0, pending.count < Self.limit, !pending.contains(mediaID) else { return }
        pending.append(mediaID)
        guard worker == nil else { return }
        let databaseURL = library.databaseURL
        worker = Task(priority: .background) { [weak self, weak library] in
            guard let self else { return }
            defer { if !Task.isCancelled { worker = nil } }
            while !Task.isCancelled, let id = pending.first, library != nil {
                let work = Task.detached(priority: .background) {
                    try? await Self.read(id, databaseURL: databaseURL)
                }
                let fact = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled else { return }
                pending.removeFirst()
                guard let fact, let database = library?.database else { continue }
                // A replacement, deletion, rename or a count supplied by the player wins the race.
                if (try? database.run("""
                    INSERT INTO media_chapter_counts(media_id,chapter_count)
                    SELECT id,? FROM media WHERE id=? AND path=? AND file_size=? AND date_modified IS ?
                    ON CONFLICT(media_id) DO NOTHING
                    """, [.integer(Int64(fact.count)), .integer(id), .text(fact.path), .integer(fact.size),
                          fact.modified.map(SQLiteValue.real) ?? .null])) == 1 {
                    library?.notifyWatchStateChanged()
                }
            }
        }
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        pending.removeAll()
    }

    func wait() async {
        while let worker { await worker.value }
    }

    private struct Fact: Sendable {
        let path: String
        let size: Int64
        let modified: Double?
        let count: Int
    }

    private nonisolated static func read(_ id: Int64, databaseURL: URL) async throws -> Fact? {
        try Task.checkCancellation()
        let db = try SQLiteDatabase(path: OrganizerFS.systemSpelling(databaseURL.path), readOnly: true, createIfMissing: false)
        defer { db.close() }
        guard let row = try db.query("""
            SELECT m.path,m.file_size,m.date_modified FROM media m
            LEFT JOIN media_chapter_counts c ON c.media_id=m.id
            WHERE m.id=? AND c.media_id IS NULL AND m.kind IN ('file','video','audio')
            """, [.integer(id)]).first,
              let path = row["path"]?.stringValue, path.hasPrefix("/"),
              let size = row["file_size"]?.intValue else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard PlaylistStore.isMediaFile(url), !PlaylistStore.isPlaylistFile(url),
              !url.pathComponents.contains(where: { ["cloudstorage", "mobile documents", ".fileprovider"].contains($0.lowercased()) }) else { return nil }

        // A locally backed directory can still represent a registered network drive.
        // Refuse it before touching a payload. Then require an ordinary, resident local file.
        let parent = url.deletingLastPathComponent()
        let scope = try OrganizerLibraryIndex(databaseURL: databaseURL, root: parent, folderID: nil)
        try scope.checkCatalogScope([], in: db)
        guard CatalogDisk.isRegular(url, root: parent) else { return nil }
        let stamp = try SignalFileStamp(url)
        guard size == 0 || stamp.bytes == size else { return nil }
        let modified = row["date_modified"]?.doubleValue
        if let modified, modified > 0 {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard attributes[.modificationDate] as? Date == Date(timeIntervalSince1970: modified) else { return nil }
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        let count = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await asset.loadChapterMetadataGroups(withTitleLocale: Locale(identifier: "en_US")).count
        } onCancel: { asset.cancelLoading() }
        try Task.checkCancellation()
        try stamp.check(url)
        return Fact(path: path, size: size, modified: modified, count: count)
    }
}
