import Foundation

/// The mount is selected as a Finder directory. A kind is a display label and availability policy,
/// never a reason to discover/mount a volume, contact a provider or request credentials.
public enum LibraryCatalogRootKind: String, Codable, Sendable {
    case local, quarkFS, cloudDrive2, webDAV, otherMount
}

public enum LibraryCatalogError: String, Error, LocalizedError, Sendable {
    case invalidRoot, rootUnavailable, sidecarScopeUnavailable, scanIncomplete, sourceChanged, invalidPageSize, itemUnavailable, databaseUnavailable
    public var errorDescription: String? {
        switch self {
        case .invalidRoot: return FL("请选择有效的媒体库文件夹。")
        case .rootUnavailable: return FL("媒体库文件夹不可用，请检查连接或挂载状态。")
        case .sidecarScopeUnavailable: return FL("当前授权不允许读取同一文件夹中的附属文件。")
        case .scanIncomplete: return FL("媒体库扫描未完成，请重试。")
        case .sourceChanged: return FL("媒体库来源已更改，请刷新后重试。")
        case .invalidPageSize: return FL("每页只能显示 1 至 200 项。")
        case .itemUnavailable: return FL("此媒体库项目已不可用。")
        case .databaseUnavailable: return FL("暂时无法访问媒体库数据库。")
        }
    }
}

public struct LibraryWallCard: Identifiable, Equatable, Sendable {
    public let id: Int64                 // Existing media.id, not a title, index, temporary URL or UUID.
    public let folderID: Int64
    public let rootKind: LibraryCatalogRootKind
    public let title: String
    public let year: Int?
    public let watched: Bool
    public let resumeSeconds: Double
    /// Seconds, nil until a valid duration has been measured. The wall never probes media.
    public private(set) var duration: Double? = nil

    init(id: Int64, folderID: Int64, rootKind: LibraryCatalogRootKind, title: String, year: Int?,
         watched: Bool, resumeSeconds: Double) {
        self.id = id; self.folderID = folderID; self.rootKind = rootKind
        self.title = title; self.year = year; self.watched = watched; self.resumeSeconds = resumeSeconds
    }

    fileprivate func withDuration(_ seconds: Double?) -> Self {
        var card = self
        card.duration = seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return card
    }
}

public struct LibraryWallCursor: Equatable, Sendable { fileprivate let beforeID: Int64 }
public struct LibraryWallPage: Sendable {
    public let cards: [LibraryWallCard]
    public let next: LibraryWallCursor?
}

/// One live attempt may undo only its own row, never one explicitly confirmed by another window.
@MainActor final class OrganizerRootClaim {
    private static let current = NSMapTable<NSString, OrganizerRootClaim>.strongToWeakObjects()
    let folder: LibraryFolder
    var id: Int64 { folder.id }
    private let key: NSString
    private static func key(_ database: URL, _ id: Int64) -> NSString {
        (database.standardizedFileURL.resolvingSymlinksInPath().path + "/\(id)") as NSString
    }
    init(_ folder: LibraryFolder, database: URL) {
        self.folder = folder
        self.key = Self.key(database, folder.id)
        Self.current.setObject(self, forKey: key)
    }
    var isProvisional: Bool { Self.current.object(forKey: key) === self }
    func release() { if isProvisional { Self.current.removeObject(forKey: key) } }
    static func confirm(_ id: Int64, database: URL) { current.removeObject(forKey: key(database, id)) }
}

extension MediaLibrary {
    static let catalogSchema = """
        CREATE TABLE IF NOT EXISTS library_catalog_root (
          folder_id INTEGER PRIMARY KEY REFERENCES folders(id) ON DELETE CASCADE,
          kind TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS library_catalog_video (
          media_id INTEGER PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE,
          folder_id INTEGER NOT NULL REFERENCES library_catalog_root(folder_id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_catalog_video_folder ON library_catalog_video(folder_id,media_id);
        """
    private static let catalogStagingSchema = """
        CREATE TEMP TABLE IF NOT EXISTS library_catalog_stage (
          run TEXT NOT NULL, path TEXT NOT NULL, owner INTEGER NOT NULL, library_owner INTEGER NOT NULL, title TEXT NOT NULL,
          ext TEXT NOT NULL, bytes INTEGER NOT NULL, modified REAL NOT NULL,
          PRIMARY KEY(run,path)
        ) WITHOUT ROWID
        """

    /// A Google picker grant identifies exactly one file, not its parent or siblings. Distinguish
    /// lack of scope from a confirmed absence of artwork; never ask for more account authority.
    nonisolated static func requireCatalogDirectoryScope(_ url: URL) throws {
        if url.scheme?.lowercased() == CloudService.googleDrive.urlScheme {
            throw LibraryCatalogError.sidecarScopeUnavailable
        }
    }

    /// Registration is explicit. Detaching and remounting at the same path retains the existing DB identity.
    /// Old folders, until re-registered here, retain the old scanner's behaviour.
    @discardableResult
    public func registerCatalogFolder(_ url: URL, kind: LibraryCatalogRootKind, recursive: Bool = true) throws -> LibraryFolder {
        try Self.requireCatalogDirectoryScope(url)
        guard let parts = CatalogDisk.components(url), !parts.isEmpty else { throw LibraryCatalogError.invalidRoot }
        guard CatalogDisk.isDirectory(url) else { throw LibraryCatalogError.rootUnavailable }
        return try storeCatalogFolder(url, kind: kind, recursive: recursive)
    }

    /// Preferred from the UI: checking a Finder/network mount can block; leave the main actor
    /// free during that filesystem operation. No media or sidecar is opened on registration.
    @discardableResult
    public func registerCatalogRoot(_ url: URL, kind: LibraryCatalogRootKind, recursive: Bool = true) async throws -> LibraryFolder {
        try Self.requireCatalogDirectoryScope(url)
        guard let parts = CatalogDisk.components(url), !parts.isEmpty else { throw LibraryCatalogError.invalidRoot }
        let available = await Task.detached(priority: .userInitiated) { CatalogDisk.isDirectory(url) }.value
        try Task.checkCancellation()
        guard available else { throw LibraryCatalogError.rootUnavailable }
        return try storeCatalogFolder(url, kind: kind, recursive: recursive)
    }

    /// The organizer has checked the local directory identity and scope. If some
    /// other window registered it meanwhile, do not convert or widen that grant.
    func registerOrganizerRoot(_ preview: OrganizerLibraryIndex) throws -> OrganizerRootClaim {
        try Self.requireCatalogDirectoryScope(preview.root)
        guard let parts = CatalogDisk.components(preview.root), !parts.isEmpty else { throw LibraryCatalogError.invalidRoot }
        let folder = try storeCatalogFolder(preview.root, kind: .local, recursive: true, preview: preview)
        return OrganizerRootClaim(folder, database: databaseURL)
    }

    /// Only for an organizer registration created by this attempt before it could journal a move.
    func rollbackOrganizerRoot(_ claim: OrganizerRootClaim) throws {
        guard claim.isProvisional else { return }
        let folder = claim.folder
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        try db.transaction {
            guard try db.scalarInt("SELECT f.id FROM folders f JOIN library_catalog_root r ON r.folder_id=f.id WHERE f.id=? AND f.path=? AND r.kind=?",
                                   [.integer(folder.id), .text(folder.url.standardizedFileURL.path), .text(LibraryCatalogRootKind.local.rawValue)]) == folder.id else { return }
            try db.run("DELETE FROM library_catalog_root WHERE folder_id=?", [.integer(folder.id)])
            try db.run("DELETE FROM folders WHERE id=?", [.integer(folder.id)])
        }
        claim.release()
        refreshFolders()
    }

    private func storeCatalogFolder(_ url: URL, kind: LibraryCatalogRootKind, recursive: Bool,
                                    preview: OrganizerLibraryIndex? = nil) throws -> LibraryFolder {
        let path = url.standardizedFileURL.path
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        let id: Int64 = try db.transaction {
            if let preview {
                try preview.checkCatalogScope([], in: db)
                for variant in OrganizerLibraryIndex.variants(path) {
                    guard try db.scalarInt("SELECT id FROM folders WHERE path=?", [.text(variant)]) == nil
                    else { throw LocalFileOrganizer.Failure.unauthorized }
                }
            }
            try db.run("""
                INSERT INTO folders(path,recursive,date_added,item_count) VALUES(?,?,?,0)
                ON CONFLICT(path) DO UPDATE SET recursive=excluded.recursive
                """, [.text(path), .integer(recursive ? 1 : 0), .real(Date().timeIntervalSince1970)])
            guard let id = try db.scalarInt("SELECT id FROM folders WHERE path=?", [.text(path)]) else {
                throw LibraryCatalogError.databaseUnavailable
            }
            try db.run("""
                INSERT INTO library_catalog_root(folder_id,kind) VALUES(?,?)
                ON CONFLICT(folder_id) DO UPDATE SET kind=excluded.kind
                """, [.integer(id), .text(kind.rawValue)])
            return id
        }
        if preview == nil { OrganizerRootClaim.confirm(id, database: databaseURL) }
        refreshFolders()
        guard let result = folders.first(where: { $0.id == id }) else { throw LibraryCatalogError.databaseUnavailable }
        return result
    }

    /// A published in-memory folder list is a presentation cache, not authority to scan a path.
    /// Resolve the current durable registration (and its current read-only/legacy mode) by PK.
    /// Use the stored URL for all I/O, never a caller's lookalike path, query, or remote authority.
    func durableScanScope(_ proposed: LibraryFolder, in db: SQLiteDatabase) throws -> (folder: LibraryFolder, kind: LibraryCatalogRootKind?) {
        let candidate = proposed.url
        guard candidate.isFileURL, ["", "localhost"].contains((candidate.host ?? "").lowercased()),
              candidate.query == nil, candidate.fragment == nil,
              !candidate.path.utf8.contains(0),
              !candidate.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let row = try db.query("""
                  SELECT f.path,f.recursive,f.last_scan,c.kind FROM folders f
                  LEFT JOIN library_catalog_root c ON c.folder_id=f.id WHERE f.id=?
                  """, [.integer(proposed.id)]).first,
              let path = row["path"]?.stringValue, path.hasPrefix("/"),
              let recursive = row["recursive"]?.boolValue, recursive == proposed.recursive else {
            throw LibraryCatalogError.sourceChanged
        }
        if candidate.path != path {
            guard try OrganizerFS.systemSpelling(candidate.path) == OrganizerFS.systemSpelling(path) else {
                throw LibraryCatalogError.sourceChanged
            }
        }
        var folder = proposed
        folder.url = URL(fileURLWithPath:path,isDirectory:true)
        // A caller's folder may be older than another window's last successful scan.
        folder.lastScan = row["last_scan"]?.doubleValue.map { Date(timeIntervalSince1970: $0) }
        let kind: LibraryCatalogRootKind?
        if let raw = row["kind"]?.stringValue {
            guard let registered = LibraryCatalogRootKind(rawValue:raw) else { throw LibraryCatalogError.sourceChanged }
            kind = registered
        } else { kind = nil }
        return (folder,kind)
    }

    /// Read only root descriptors. No enumeration/stat of registered network folders just to
    /// decide who owns a row. Other live library instances can add, revoke or change a folder.
    func durableScanFolders(_ db: SQLiteDatabase) throws -> [LibraryFolder] {
        try db.query("SELECT id,path,recursive FROM folders ORDER BY id").map { row in
            guard let id=row["id"]?.intValue, let p=row["path"]?.stringValue, p.hasPrefix("/"),
                  let recursive=row["recursive"]?.boolValue else { throw LibraryCatalogError.sourceChanged }
            var f=LibraryFolder(url:URL(fileURLWithPath:p,isDirectory:true),recursive:recursive)
            f.id=id;return f
        }
    }

    struct LegacyCatalogBoundaries: Equatable {
        var excludedSubtrees: Set<String> = []
        var insideRegisteredMount = false
    }

    /// A normal recursive scan must not enter the separate catalog below it. An explicitly
    /// selected legacy child within a declared mount may still list music and preserve IDs,
    /// but a background folder scan is not permission to open media payloads on that mount.
    func legacyCatalogBoundaries(_ folder: LibraryFolder, in db: SQLiteDatabase) throws -> LegacyCatalogBoundaries {
        guard let base = CatalogDisk.components(folder.url) else { throw LibraryCatalogError.sourceChanged }
        var result = LegacyCatalogBoundaries()
        for row in try db.query("SELECT f.path,c.kind FROM library_catalog_root c JOIN folders f ON f.id=c.folder_id") {
            guard let path=row["path"]?.stringValue, path.hasPrefix("/"),
                  let parts=CatalogDisk.components(URL(fileURLWithPath:path,isDirectory:true)),
                  let raw=row["kind"]?.stringValue, let kind=LibraryCatalogRootKind(rawValue:raw) else { throw LibraryCatalogError.sourceChanged }
            if parts.count > base.count, parts.starts(with:base) {
                // Foundation may emit /private/var while the registered URL uses /var.
                // Compare the same lexical component spelling on both sides; never resolve user symlinks.
                result.excludedSubtrees.insert("/" + parts.joined(separator:"/"))
            } else if kind != .local, base.count > parts.count, base.starts(with:parts) {
                result.insideRegisteredMount = true
            }
        }
        return result
    }

    func catalogRootKind(id: Int64) throws -> LibraryCatalogRootKind? {
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        guard let row = try db.query("SELECT kind FROM library_catalog_root WHERE folder_id=?", [.integer(id)]).first else { return nil }
        guard let key = row["kind"]?.stringValue, let kind = LibraryCatalogRootKind(rawValue: key) else {
            throw LibraryCatalogError.sourceChanged
        }
        return kind
    }

    private struct CatalogOwner: Equatable {
        let id: Int64
        let path: String
        let recursive: Bool
        let kind: String?
    }

    private struct CatalogOwnerState {
        let owner: CatalogOwner
        let fullScan: Date?
    }

    // Optional metadata in the existing settings table. Old libraries without it are unstamped.
    private static let catalogPublicationsKey = "library.catalog.publications.v1"

    /// Missing is a legacy library; unreadable must fence scans, never act like an empty map.
    private func catalogPublications(_ db: SQLiteDatabase) throws -> [String: String]? {
        let key = SQLiteValue.text(Self.catalogPublicationsKey)
        guard let row = try db.query("SELECT value FROM settings WHERE key=?", [key]).first else { return [:] }
        guard case .text(let value)? = row["value"] else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: Data(value.utf8))
    }

    private func writePublications(_ publications: [String: String], in db: SQLiteDatabase) throws {
        let encoded = String(decoding: try JSONEncoder().encode(publications), as: UTF8.self)
        try db.run("""
            INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value
            """, [.text(Self.catalogPublicationsKey), .text(encoded)])
    }

    /// Called only under BEGIN IMMEDIATE, using the roots visible in that same transaction.
    private func renewPublications(_ current: [CatalogOwnerState], in db: SQLiteDatabase) throws {
        let fresh = Dictionary(uniqueKeysWithValues: current.map { (String($0.owner.id), UUID().uuidString) })
        try writePublications(fresh, in: db)
    }

    private func catalogOwnerStates(_ db: SQLiteDatabase) throws -> [CatalogOwnerState] {
        try db.query("""
            SELECT f.id,f.path,f.recursive,f.last_scan,c.kind FROM folders f
            LEFT JOIN library_catalog_root c ON c.folder_id=f.id
            ORDER BY f.id
            """).map { row in
            guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue, path.hasPrefix("/"),
                  let recursive = row["recursive"]?.boolValue else { throw LibraryCatalogError.sourceChanged }
            return CatalogOwnerState(
                owner: CatalogOwner(id: id, path: path, recursive: recursive, kind: row["kind"]?.stringValue),
                fullScan: row["last_scan"]?.doubleValue.map { Date(timeIntervalSince1970: $0) }
            )
        }
    }

    /// Indexes only names and stat metadata. Incomplete, cancelled or offline scans leave the last
    /// completed snapshot intact. Removing an item from the wall never deletes media or history.
    func scanCatalog(_ folder: LibraryFolder, kind: LibraryCatalogRootKind) async throws {
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        let roots = try catalogOwnerStates(db)
        let owners = roots.map(\.owner)
        let requested = CatalogOwner(id: folder.id, path: folder.url.path, recursive: folder.recursive, kind: kind.rawValue)
        guard let baseline = roots.first(where: { $0.owner == requested }),
              baseline.fullScan == folder.lastScan else { throw LibraryCatalogError.sourceChanged }
        let registered = Set(owners.filter { $0.kind != nil }.map(\.id))
        var ownership = LibraryScanOwnership(
            owners.map { ($0.id, $0.path, $0.recursive) }, registered: registered, fallback: folder.id)
        let fileRevision = try CatalogOrganizerBridge.revision(db)
        guard let publications = try catalogPublications(db) else {
            try db.transaction {
                try Task.checkCancellation()
                // A peer may already have repaired the row while we waited for the lock.
                if try catalogPublications(db) == nil { try renewPublications(catalogOwnerStates(db), in: db) }
            }
            throw LibraryCatalogError.sourceChanged
        }
        let runID = UUID().uuidString
        let run = SQLiteValue.text(runID)
        try db.execute(Self.catalogStagingSchema)
        defer { _ = try? db.run("DELETE FROM library_catalog_stage WHERE run=?", [run]) }
        let stage = try db.prepare("""
            INSERT INTO library_catalog_stage(run,path,owner,library_owner,title,ext,bytes,modified) VALUES(?,?,?,?,?,?,?,?)
            """)
        let walker = CatalogWalk(root: folder.url, recursive: folder.recursive)
        var mediaOwners: Set<Int64> = [folder.id]
        var wallOwners: Set<Int64> = [folder.id]
        var count = 0
        while let batch = try await walker.next() {
            try Task.checkCancellation()
            guard !batch.isEmpty else { continue }
            try db.transaction {
                for e in batch {
                    let path = e.url.standardizedFileURL.path
                    let owners = ownership.owners(path: path, directory: e.url.deletingLastPathComponent().standardizedFileURL.path)
                    let libOwner = owners.library, owner = owners.catalog
                    mediaOwners.insert(libOwner)
                    wallOwners.insert(owner)
                    try stage.bind([run, .text(path), .integer(owner), .integer(libOwner), .text(e.url.deletingPathExtension().lastPathComponent),
                              .text(e.url.pathExtension.lowercased()), .integer(e.bytes), .real(e.modified)])
                    _ = try stage.step()
                }
            }
            count += batch.count
        }
        try Task.checkCancellation()
        // Mount managers may leave an empty ordinary directory at the mountpoint when disconnected.
        // An empty re-scan of a previously populated network root is inconclusive, not proof of deletion.
        if kind != .local, count == 0,
           (try db.scalarInt("SELECT 1 FROM library_catalog_video WHERE folder_id=? LIMIT 1", [.integer(folder.id)])) != nil {
            throw LibraryCatalogError.rootUnavailable
        }
        let now = SQLiteValue.real(Date().timeIntervalSince1970)
        let published = try db.transaction { () throws -> Bool in
            try Task.checkCancellation()
            // Recheck under the same immediate write transaction as the snapshot publication.
            let current = try catalogOwnerStates(db)
            guard var currentPublications = try catalogPublications(db) else {
                try renewPublications(current, in: db)
                return false // Commit the new generations without publishing stale rows.
            }
            guard try CatalogOrganizerBridge.revision(db) == fileRevision,
                  current.map(\.owner) == owners else { throw LibraryCatalogError.sourceChanged }
            let previous = try db.query("""
                SELECT DISTINCT m.folder_id AS library_owner,v.folder_id AS wall_owner
                FROM library_catalog_stage s JOIN media m ON m.path=s.path
                LEFT JOIN library_catalog_video v ON v.media_id=m.id
                WHERE s.run=? AND (m.folder_id IS NOT s.library_owner OR v.folder_id IS NOT s.owner)
                """, [run])
            for row in previous {
                if let id = row["library_owner"]?.intValue { mediaOwners.insert(id) }
                if let id = row["wall_owner"]?.intValue { wallOwners.insert(id) }
            }
            let touched = mediaOwners.union(wallOwners)
            for (before, after) in zip(roots, current) where touched.contains(before.owner.id) {
                let owner = String(before.owner.id)
                guard publications[owner] == currentPublications[owner], before.fullScan == after.fullScan else {
                    throw LibraryCatalogError.sourceChanged
                }
            }
            try db.run("""
                INSERT INTO media(path,folder_id,title,kind,container,file_size,date_added,date_modified)
                SELECT path,library_owner,title,'file',ext,bytes,?,modified FROM library_catalog_stage WHERE run=?
                ON CONFLICT(path) DO UPDATE SET folder_id=excluded.folder_id,file_size=excluded.file_size,date_modified=excluded.date_modified
                WHERE media.folder_id IS NOT excluded.folder_id OR media.file_size IS NOT excluded.file_size
                   OR media.date_modified IS NOT excluded.date_modified
                """, [now, run])
            try db.run("""
                INSERT INTO library_catalog_video(media_id,folder_id)
                SELECT m.id,s.owner FROM library_catalog_stage s JOIN media m ON m.path=s.path WHERE s.run=?
                ON CONFLICT(media_id) DO UPDATE SET folder_id=excluded.folder_id
                WHERE library_catalog_video.folder_id<>excluded.folder_id
                """, [run])
            // Do not detach an existing audio/history-only row that this video wall never owned.
            try db.run("""
                UPDATE media SET folder_id=NULL WHERE folder_id=? AND id IN
                  (SELECT media_id FROM library_catalog_video WHERE folder_id=?) AND NOT EXISTS
                  (SELECT 1 FROM library_catalog_stage s WHERE s.run=? AND s.path=media.path)
                """, [.integer(folder.id), .integer(folder.id), run])
            try db.run("""
                DELETE FROM library_catalog_video WHERE folder_id=? AND NOT EXISTS
                  (SELECT 1 FROM media m JOIN library_catalog_stage s ON s.path=m.path AND s.run=?
                   WHERE m.id=library_catalog_video.media_id)
                """, [.integer(folder.id), run])
            try db.run("UPDATE folders SET last_scan=? WHERE id=?", [now, .integer(folder.id)])
            for id in mediaOwners {
                try db.run("UPDATE folders SET item_count=(SELECT COUNT(*) FROM media WHERE folder_id=?) WHERE id=?",
                           [.integer(id), .integer(id)])
            }
            // Touching part of a nested root fences older scans without claiming that root was fully scanned.
            let registeredOwners = Set(owners.map { String($0.id) })
            currentPublications = currentPublications.filter { registeredOwners.contains($0.key) }
            for id in touched { currentPublications[String(id)] = runID }
            try writePublications(currentPublications, in: db)
            try Task.checkCancellation() // a cancellation during the merge rolls back the whole snapshot
            return true
        }
        guard published else { throw LibraryCatalogError.sourceChanged }
    }

    static func catalogPageSQL(hasCursor: Bool) -> String {
        catalogPageSQL(hasCursor: hasCursor, filtered: false)
    }

    private static func catalogPageSQL(hasCursor: Bool, filtered: Bool) -> String {
        let predicate = (hasCursor ? "AND v.media_id < ? " : "") + (filtered ? "AND v.folder_id = ?" : "")
        return """
            SELECT m.id,m.title,m.watched,m.resume_position,m.duration,v.folder_id,c.kind,i.title AS identified_title,i.year
            FROM library_catalog_video v JOIN media m ON m.id=v.media_id
            JOIN library_catalog_root c ON c.folder_id=v.folder_id
            LEFT JOIN media_identity i ON i.media_id=m.id
            WHERE 1=1 \(predicate) ORDER BY v.media_id DESC LIMIT ?
            """
    }

    /// Seek pagination by the stable key, newest indexed ID first. New inserts never shift the
    /// next page. Only explicitly registered roots are shown: playback history is not a discovery source.
    public func catalogPage(after cursor: LibraryWallCursor? = nil, limit: Int = 60) throws -> LibraryWallPage {
        try wallPage(folderID: nil, after: cursor, limit: limit)
    }

    public func catalogPage(folderID: Int64, after cursor: LibraryWallCursor? = nil, limit: Int = 60) throws -> LibraryWallPage {
        try wallPage(folderID: folderID, after: cursor, limit: limit)
    }

    /// Wall ownership may differ from media.folder_id (e.g. nested legacy folders).
    public func catalogCount(folderID: Int64? = nil) throws -> Int {
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        let sql = "SELECT COUNT(*) FROM library_catalog_video" + (folderID == nil ? "" : " WHERE folder_id=?")
        let parameters: [SQLiteValue] = folderID.map { [.integer($0)] } ?? []
        return Int(try db.scalarInt(sql, parameters) ?? 0)
    }

    private func wallPage(folderID: Int64?, after cursor: LibraryWallCursor?, limit: Int) throws -> LibraryWallPage {
        guard (1...200).contains(limit) else { throw LibraryCatalogError.invalidPageSize }
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        var parameters = cursor.map { [SQLiteValue.integer($0.beforeID)] } ?? []
        if let folderID { parameters.append(.integer(folderID)) }
        parameters.append(.integer(Int64(limit + 1)))
        let rows = try db.query(Self.catalogPageSQL(hasCursor: cursor != nil, filtered: folderID != nil), parameters)
        let cards = try rows.prefix(limit).map { r -> LibraryWallCard in
            guard let id = r["id"]?.intValue, let folder = r["folder_id"]?.intValue,
                  let k = r["kind"]?.stringValue, let kind = LibraryCatalogRootKind(rawValue: k) else {
                throw LibraryCatalogError.databaseUnavailable
            }
            let title = r["identified_title"]?.stringValue ?? ""
            return LibraryWallCard(id: id, folderID: folder, rootKind: kind,
                                   title: title.isEmpty ? (r["title"]?.stringValue ?? "") : title,
                                   year: r["year"]?.intValue.map(Int.init), watched: r["watched"]?.boolValue ?? false,
                                   resumeSeconds: r["resume_position"]?.doubleValue ?? 0)
                .withDuration(r["duration"]?.doubleValue)
        }
        return LibraryWallPage(cards: cards, next: rows.count > limit ? cards.last.map { LibraryWallCursor(beforeID: $0.id) } : nil)
    }

    func catalogLocation(_ id: Int64) throws -> (url: URL, root: URL) {
        guard let db = database else { throw LibraryCatalogError.databaseUnavailable }
        guard let row = try db.query("""
            SELECT m.path AS file, f.path AS root FROM media m JOIN library_catalog_video v ON v.media_id=m.id
            JOIN folders f ON f.id=v.folder_id WHERE m.id=? LIMIT 1
            """, [.integer(id)]).first, let path = row["file"]?.stringValue, let root = row["root"]?.stringValue,
              path.hasPrefix("/"), root.hasPrefix("/") else { throw LibraryCatalogError.itemUnavailable }
        return (URL(fileURLWithPath: path), URL(fileURLWithPath: root, isDirectory: true))
    }

    /// A click opens via the existing in-place player. Constructing this request neither starts
    /// playback nor changes history. The existing session resolves history/resume for the same path.
    public func catalogPlaybackRequest(id: Int64) async throws -> FlayerOpenRequest {
        let location = try catalogLocation(id)
        guard await Task.detached(priority: .userInitiated, operation: {
            CatalogDisk.isRegular(location.url, root: location.root)
        }).value else { throw LibraryCatalogError.itemUnavailable }
        try Task.checkCancellation()
        let current = try catalogLocation(id)
        guard current == location else { throw LibraryCatalogError.sourceChanged }
        return FlayerOpenRequest(source: .files([location.url]), autoplay: true)
    }
}
