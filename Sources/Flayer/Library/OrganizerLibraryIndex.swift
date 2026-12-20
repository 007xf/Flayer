import Darwin
import Foundation

enum OrganizerIndexPass { case preflight, apply, undo }

/// One fresh, existing-only SQLite connection per callback. Filesystem intent remains in the
/// separate write-ahead journal. The receipt marker is committed together with the path changes.
struct OrganizerLibraryIndex: Sendable {
    let databaseURL: URL, root: URL
    private(set) var folderID: Int64?
    let databaseKey: OrganizerFS.Key
    struct Saved: Codable {
        var mediaID: Int64?
        var folderID: Int64?
        var path: String? = nil
    }
    struct Marker: Codable { let version: Int; let rows: [Saved] }

    init(databaseURL: URL, root: URL, folderID: Int64?) throws {
        self.databaseURL = databaseURL; self.root = root; self.folderID = folderID
        databaseKey = try Self.identity(databaseURL)
    }

    /// Bind the original database identity and root, not a newly resolved location.
    func registered(as id: Int64) -> Self {
        var result = self
        result.folderID = id
        return result
    }

    static func identity(_ url: URL) throws -> OrganizerFS.Key {
        var s = stat()
        guard lstat(try OrganizerFS.validateURL(url), &s) == 0,
              s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw LocalFileOrganizer.Failure.indexConflict }
        return OrganizerFS.Key(s)
    }

    static func target(_ record: OrganizerRecord, _ i: Int, root: URL) -> String {
        if record.action == .trash { return "flayer-organizer-trash://local/\(record.id.uuidString)/\(i)" }
        return root.standardizedFileURL.path + "/" + record.steps[i].to
    }
    /// The existing library stores standardized paths, but older importers may have kept the
    /// physical /private spelling. Treat only Darwin's three equivalent root aliases alike.
    static func variants(_ value: String) -> [String] {
        for c in ["tmp", "var", "etc"] {
            if value.hasPrefix("/" + c + "/") { return [value, "/private" + value] }
            if value.hasPrefix("/private/" + c + "/") { return [value, String(value.dropFirst(8))] }
        }
        return [value]
    }
    /// The mount's registered *use* is authoritative even when its backing directory is
    /// physically on APFS. A plain/local ancestor must not become a route to a read-only child.
    func checkCatalogScope(_ relative: [String]) throws {
        guard try Self.identity(databaseURL) == databaseKey else { throw LocalFileOrganizer.Failure.indexConflict }
        let db = try SQLiteDatabase(path: OrganizerFS.systemSpelling(databaseURL.path), readOnly: true, createIfMissing: false)
        defer { db.close() }
        try checkCatalogScope(relative, in: db)
    }

    func checkCatalogScope(_ relative: [String], in db: SQLiteDatabase) throws {
        guard try db.scalarInt("SELECT 1 FROM sqlite_master WHERE type='table' AND name='library_catalog_root'") != nil else { return }
        let readOnly = try db.query("""
            SELECT f.path FROM library_catalog_root c JOIN folders f ON f.id=c.folder_id WHERE c.kind IS NOT ?
            """, [.text(LibraryCatalogRootKind.local.rawValue)])
        guard !readOnly.isEmpty else { return }
        let protected = try readOnly.map { row -> String in
            guard let path = row["path"]?.stringValue, path.hasPrefix("/") else { throw LocalFileOrganizer.Failure.unauthorized }
            return OrganizerFS.canonicalKey(try OrganizerFS.systemSpelling(path))
        }
        let base = OrganizerFS.canonicalKey(try OrganizerFS.systemSpelling(OrganizerFS.validateURL(root)))
        func denyIfProtected(_ path: String) throws {
            guard !protected.contains(where: { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") })
            else { throw LocalFileOrganizer.Failure.unauthorized }
        }
        try denyIfProtected(base)
        for value in relative {
            let path = try OrganizerFS.named(value).joined(separator: "/")
            try denyIfProtected((base == "/" ? "" : base) + "/" + OrganizerFS.canonicalKey(path))
        }
    }

    static func args(_ count: Int) -> String { Array(repeating: "?", count: count).joined(separator: ",") }

    func sync(_ record: OrganizerRecord, _ pass: OrganizerIndexPass) throws {
        typealias F = LocalFileOrganizer.Failure
        guard let folderID else { throw F.unauthorized }
        guard try Self.identity(databaseURL) == databaseKey else { throw F.indexConflict }
        let db = try SQLiteDatabase(path: OrganizerFS.systemSpelling(databaseURL.path), readOnly: pass == .preflight, createIfMissing: false)
        defer { db.close() }
        var tables = ["media","history","playlist_items","bookmarks","subtitles","media_placement"]
        if db.tableExists("vod_item") { tables.append("vod_item") }
        let original = record.steps.map { root.standardizedFileURL.path + "/" + $0.from }
        let target = record.steps.indices.map { Self.target(record, $0, root: root) }
        let src = pass == .undo ? target : original, dst = pass == .undo ? original : target
        let entries = src.indices.flatMap { i in Self.variants(src[i]).map { (key: $0, index: i) } }
        let old = entries.map { SQLiteValue.text($0.key) }, new = dst.flatMap(Self.variants).map(SQLiteValue.text)
        let marks = Self.args(old.count)
        let byVariant = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.index) })
        let code = "local-organizer-index-v1:" + record.id.uuidString
        func occupied(_ paths: [SQLiteValue]) throws -> Bool {
            for table in tables {
                if !(try db.query("SELECT 1 FROM \(table) WHERE path IN (\(Self.args(paths.count))) LIMIT 1", paths)).isEmpty { return true }
            }
            return false
        }
        func work() throws {
            try checkCatalogScope(record.receipt.entries.flatMap { [$0.from] + ($0.to.map { [$0] } ?? []) }, in: db)
            let registeredRows = try db.query("SELECT path FROM folders WHERE id=?", [.integer(folderID)])
            guard let registered = registeredRows.first,
                  registered["path"]?.stringValue == root.standardizedFileURL.path else { throw F.unauthorized }
            let encoded = try db.query("SELECT value FROM settings WHERE key=?", [.text(code)]).first?["value"]?.stringValue
            var saved: [Saved]?
            if let encoded {
                guard let marker = try? JSONDecoder().decode(Marker.self, from: Data(encoded.utf8)),
                      marker.version == 1, marker.rows.count == src.count else { throw F.indexConflict }
                if pass != .undo { return } // DB already committed before the filesystem receipt finished.
                saved = marker.rows
            } else if pass == .undo {
                // No forward DB commit, or a previous undo already committed. Never remap
                // records from a newly occupied unrelated location.
                guard try !occupied(old) else { throw F.indexConflict }
                return
            }
            guard try !occupied(new) else { throw F.indexConflict }
            if pass == .preflight { return }
            let rows = try db.query("SELECT path,id,folder_id,file_size FROM media WHERE path IN (\(marks))", old)
            var indexed: [Int:[String:SQLiteValue]] = [:]
            for row in rows {
                guard let p = row["path"]?.stringValue, let i = byVariant[p], indexed[i] == nil else { throw F.indexConflict }
                indexed[i] = row
            }
            let previous = src.indices.map { Saved(mediaID: indexed[$0]?["id"]?.intValue,
                                                   folderID: indexed[$0]?["folder_id"]?.intValue, path: indexed[$0]?["path"]?.stringValue) }
            let folders = try db.query("SELECT id,path,recursive FROM folders").compactMap { r -> (Int64,String,Bool)? in
                guard let id = r["id"]?.intValue, let path = r["path"]?.stringValue else { return nil }
                return (id,path,r["recursive"]?.boolValue ?? true)
            }.sorted { $0.1.count == $1.1.count ? $0.0 < $1.0 : $0.1.count > $1.1.count }
            func owner(_ path: String) -> Int64? {
                guard path.hasPrefix("/") else { return nil }
                let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
                return folders.first { parent == $0.1 || ($0.2 && path.hasPrefix($0.1 == "/" ? "/" : $0.1 + "/")) }?.0
            }
            var ownership: [Int64?] = [], output = dst
            for i in src.indices {
                if let saved {
                    if let expected = saved[i].mediaID {
                        if previous[i].mediaID != expected {
                            // An explicit independent history purge may have removed this media row.
                            guard previous[i].mediaID == nil,
                                  try db.query("SELECT id FROM media WHERE id=?", [.integer(expected)]).isEmpty else { throw F.indexConflict }
                        }
                        if let physicalSpelling = saved[i].path, Self.variants(dst[i]).contains(physicalSpelling) { output[i] = physicalSpelling }
                        let oldID = saved[i].folderID
                        ownership.append(oldID == nil || folders.contains(where: { $0.0 == oldID }) ? oldID : owner(dst[i]))
                    } else if previous[i].mediaID != nil {
                        // A subsequent scan may have materialized an untracked media row.
                        guard indexed[i]?["file_size"]?.intValue == record.steps[i].file.bytes else { throw F.indexConflict }
                        ownership.append(owner(dst[i]))
                    } else { ownership.append(nil) }
                } else { ownership.append(owner(dst[i])) }
            }
            // At most 2 physical aliases per path * 128 items * 3 parameters = 768,
            // within even SQLite's historical 999-variable limit. One update per table.
            let values = Array(repeating:"(?,?,?)",count:entries.count).joined(separator:",")
            var map: [SQLiteValue] = []
            for e in entries {
                map += [.text(e.key),.text(output[e.index]),ownership[e.index].map(SQLiteValue.integer) ?? .null]
            }
            let prefix = "WITH shifts(src,dst,owner) AS (VALUES " + values + ") "
            try db.run(prefix + "UPDATE media SET path=(SELECT dst FROM shifts WHERE src=media.path), folder_id=(SELECT owner FROM shifts WHERE src=media.path) WHERE path IN (SELECT src FROM shifts)",map)
            for table in tables.dropFirst() {
                try db.run(prefix + "UPDATE \(table) SET path=(SELECT dst FROM shifts WHERE src=\(table).path) WHERE path IN (SELECT src FROM shifts)",map)
            }
            try CatalogOrganizerBridge.reconcile(db, record: record, source: src, destination: output,
                                               previousIDs: previous.map(\.mediaID), libraryOwners: ownership)
            let affected = Set(previous.compactMap(\.folderID) + ownership.compactMap { $0 })
            if !affected.isEmpty {
                try db.run("UPDATE folders SET item_count=(SELECT COUNT(*) FROM media WHERE folder_id=folders.id) WHERE id IN (\(Self.args(affected.count)))",
                           affected.map(SQLiteValue.integer))
            }
            if pass == .apply {
                let data = try JSONEncoder().encode(Marker(version: 1, rows: previous))
                try db.run("INSERT INTO settings(key,value) VALUES(?,?)",
                           [.text(code), .text(String(decoding:data,as:UTF8.self))])
            } else {
                try db.run("DELETE FROM settings WHERE key=?", [.text(code)])
            }
        }
        if pass == .preflight { try work() } else { try db.transaction { try work() } }
    }
}
