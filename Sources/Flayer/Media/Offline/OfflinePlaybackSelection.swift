import Foundation

/// This is an opaque selection of an existing library row, never a local path override.
struct OfflinePlaybackSelection: Sendable {
    let identity: OfflineEpisodeIdentity, store: OfflineEpisodeService, original: URL

    @MainActor init(_ id: OfflineEpisodeIdentity, in library: MediaLibrary, store: OfflineEpisodeService) throws {
        guard let item = library.item(id: id.mediaID), id.mediaID > 0,
              OfflinePersonalFileSource.clean(item.url), offlineHash(item.url.absoluteString) == id.locator else {
            throw OfflineEpisodeError.identityChanged
        }
        self.identity = id; self.store = store; self.original = item.url
    }
    @MainActor private func row(in library: MediaLibrary) throws -> LibraryItem {
        guard let item = library.item(id: identity.mediaID), item.url == original,
              offlineHash(item.url.absoluteString) == identity.locator else { throw OfflineEpisodeError.identityChanged }
        return item
    }
    @MainActor func logicalSource(in library: MediaLibrary, drives: any RemoteDriveResolving) throws -> MediaSource {
        let item = try row(in: library)
        var logical = MediaSource(url: item.url, kind: .url, title: item.title)
        logical.driveID = drives.driveID(of: item.url)
        guard let saved = MediaPersistence.resumeSource(logical), saved.url == item.url else { throw OfflineEpisodeError.permissionRequired }
        return logical
    }
    @MainActor func acquire(in library: MediaLibrary) async throws -> OfflinePlaybackBacking {
        _ = try row(in: library)
        return try await OfflinePlaybackBacking(lease: store.lease(identity, beside: library.databaseURL), store: store)
    }
    @MainActor func toggleFavorite(in library: MediaLibrary) throws -> Bool {
        let item = try row(in: library)
        guard let db = library.database else { throw OfflineEpisodeError.storeUnavailable }
        let saved = try db.transaction {
            guard try db.scalarInt("SELECT id FROM media WHERE id=? AND path=?", [.integer(item.id), .text(original.absoluteString)]) == item.id else {
                throw OfflineEpisodeError.identityChanged
            }
            if try db.run("DELETE FROM favorites WHERE media_id=?", [.integer(item.id)]) > 0 { return false }
            try db.run("INSERT INTO favorites(media_id,date_added) VALUES(?,?)", [.integer(item.id), .real(Date().timeIntervalSince1970)])
            return true
        }
        library.refreshFavorites(); return saved
    }
    @MainActor func addBookmark(in library: MediaLibrary, time: Double, title: String) throws -> LibraryBookmark {
        let item = try row(in: library)
        guard time.isFinite, let db = library.database else { throw OfflineEpisodeError.storeUnavailable }
        let stamp = max(0, time)
        let n = try db.run("INSERT INTO bookmarks(media_id,path,time,title,date_added) SELECT id,path,?,?,? FROM media WHERE id=? AND path=?",
                           [.real(stamp), .text(title), .real(Date().timeIntervalSince1970), .integer(item.id), .text(original.absoluteString)])
        guard n == 1 else { throw OfflineEpisodeError.identityChanged }
        var b = LibraryBookmark(url: original, time: stamp, title: title); b.id = db.lastInsertRowID; b.mediaID = item.id
        return b
    }
    /// A directly opened cache path cannot become an independently synced history/favorite/playlist row.
    static func isManagedBackingPath(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let parts = url.standardizedFileURL.pathComponents.suffix(3)
        guard parts.count == 3, parts.first == "FlayerOfflineEpisodes-v1" else { return false }
        let folder = parts[parts.index(after: parts.startIndex)], file = String(url.deletingPathExtension().lastPathComponent)
        guard folder.hasPrefix("asset-") || folder.hasPrefix("stage-"), UUID(uuidString: String(folder.dropFirst(6))) != nil else { return false }
        return file == "media" || file == "caption"
    }
}

/// One concrete acquisition, independent of coordinator generation. Multiple cleanup paths can race
/// without releasing a replacement's lease or returning this lease more than once.
final class OfflinePlaybackBacking: @unchecked Sendable {
    let lease: OfflinePlaybackLease
    private let store: OfflineEpisodeService, lock = NSLock()
    private var returned = false
    init(lease: OfflinePlaybackLease, store: OfflineEpisodeService) { self.lease = lease; self.store = store }
    private func claimRelease() -> Bool { lock.withLock { if returned { return false }; returned = true; return true } }
    func release() async { if claimRelease() { await store.release(lease.id) } }
    deinit {
        if claimRelease() { let store = self.store, id = lease.id; Task { await store.release(id) } }
    }
}
