import Foundation
import SQLite3

/// Only this actor opens a separate READONLY library connection. No drive adapters, directories, player,
/// real account registry, history writes, filesystem enumeration or HTTP client are used to evaluate rules.
actor SmartPlaylistReader {
    private let url: URL
    init(url: URL) { self.url = url }

    private func connect() throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: url.path, readOnly: true)
        try db.registerDirectScalar("flayer_smart_kind", arity: 1) { context, count, values in
            guard count == 1, let values, sqlite3_value_bytes(values[0]) <= 8192,
                  let raw = sqlite3_value_text(values[0]) else { sqlite3_result_null(context); return }
            let path = String(cString: raw)
            let ext: String
            if path.hasPrefix("/") { ext = (path as NSString).pathExtension.lowercased() }
            else { ext = URLComponents(string: path)?.path.pathExtensionForSmartPlaylist ?? "" }
            if PlaylistStore.audioExtensions.contains(ext) { SQLiteDatabase.returnText("audio", to: context) }
            else if PlaylistStore.mediaExtensions.contains(ext) && !PlaylistStore.playlistExtensions.contains(ext) {
                SQLiteDatabase.returnText("video", to: context)
            } else { sqlite3_result_null(context) }
        }
        try db.registerDirectScalar("flayer_smart_cloud_file", arity: 1) { context, count, values in
            guard count == 1, let values, sqlite3_value_bytes(values[0]) <= 8192,
                  let raw = sqlite3_value_text(values[0]) else { sqlite3_result_int(context, 0); return }
            sqlite3_result_int(context, CloudDriveAddress.resourceRoot(for: String(cString: raw)) == nil ? 0 : 1)
        }
        return db
    }

    private func filter(_ rule: SmartPlaylistRule, access: SmartPlaylistAccess, asOf: Double) throws -> (String, [SQLiteValue]) {
        let expr = try rule.compile(asOf: asOf)
        _ = try access.scope.validatedKey()
        switch access.privacy {
        case .privateSession: throw SmartPlaylistError.privacyRestricted
        case .historyOff:
            // OR groups also fail closed; never treat protected history as "unwatched".
            guard !expr.usesHistory, access.scope == .local else { throw SmartPlaylistError.privacyRestricted }
        case .standard: break
        }
        let scope: String
        var args: [SQLiteValue] = []
        switch access.scope {
        case .local:
            scope = """
                m.path >= '/' AND m.path < '0' AND length(m.path) BETWEEN 2 AND 8192
                AND substr(m.path,2,1) <> '/' AND instr(m.path,char(0)) = 0
                """ + (access.privacy == .historyOff ? " AND EXISTS (SELECT 1 FROM folders AS folder WHERE folder.id = m.folder_id)" : "")
        case .cloud(let ref):
            let prefix = ref.service.urlScheme + "://" + ref.key
            scope = "m.path >= ? AND m.path < ? AND instr(m.path,char(0)) = 0 AND flayer_smart_cloud_file(m.path) = 1"
            args = [.text(prefix + "/"), .text(prefix + "0")]
        }
        return ("(\(scope)) AND (\(expr.sql))", args + expr.bindings)
    }

    /// One WAL read snapshot per page. Use immutable row IDs and at most 256 candidates between cancellation checks,
    /// even if no row matches; a very sparse rule does not read all rows into Swift or monopolize the main actor.
    func matches(_ rule: SmartPlaylistRule, access: SmartPlaylistAccess, beforeID: Int64?, limit: Int,
                 asOf: Double) throws -> [SmartPlaylistMatch] {
        try Task.checkCancellation()
        let (clause, bindings) = try filter(rule, access: access, asOf: asOf)
        let db = try connect()
        defer { db.close() }
        try db.execute("BEGIN DEFERRED TRANSACTION")
        defer { try? db.execute("ROLLBACK") } // Read-only snapshot; there is nothing to commit.
        guard (1...100).contains(limit), beforeID.map({ $0 > 0 }) != false else { throw SmartPlaylistError.invalidPage }
        var upper = beforeID.map { $0 - 1 } ?? Int64.max
        var matches: [SmartPlaylistMatch] = []
        while upper > 0 && matches.count <= limit {
            try Task.checkCancellation()
            let floor = try db.scalarInt("""
                SELECT id FROM media WHERE id BETWEEN 1 AND ? ORDER BY id DESC LIMIT 1 OFFSET 255
                """, [.integer(upper)]) ?? 1
            let rows = try db.query("""
                SELECT m.id, substr(m.title,1,512) AS title, m.duration FROM media AS m NOT INDEXED
                WHERE m.id BETWEEN ? AND ? AND \(clause) ORDER BY m.id DESC LIMIT ?
                """, [.integer(floor), .integer(upper)] + bindings + [.integer(Int64(limit + 1 - matches.count))])
            for row in rows {
                guard let id = row["id"]?.intValue, let title = row["title"]?.stringValue else {
                    throw SmartPlaylistError.databaseUnavailable
                }
                let seconds = row["duration"]?.doubleValue
                matches.append(.init(id: id, title: title, duration: seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }))
            }
            upper = floor - 1
        }
        try Task.checkCancellation()
        return matches
    }

    /// A user picked one row. Recheck scope, membership and current path rather than opening an old or foreign URL.
    func source(_ rule: SmartPlaylistRule, mediaID: Int64, access: SmartPlaylistAccess, asOf: Double) throws -> MediaSource {
        try Task.checkCancellation()
        guard mediaID > 0 else { throw SmartPlaylistError.notFound }
        let (clause, bindings) = try filter(rule, access: access, asOf: asOf)
        let db = try connect()
        defer { db.close() }
        guard let row = try db.query("""
            SELECT m.path, substr(m.title,1,512) AS title FROM media AS m WHERE m.id = ? AND \(clause) LIMIT 1
            """, [.integer(mediaID)] + bindings).first, let path = row["path"]?.stringValue else { throw SmartPlaylistError.notFound }
        let title = row["title"]?.stringValue ?? ""
        try Task.checkCancellation()
        switch access.scope {
        case .local:
            return MediaSource(url: URL(fileURLWithPath: path, isDirectory: false), kind: .file, title: title)
        case .cloud(let ref):
            let address = CloudDriveAddress(service: ref.service, accountKey: ref.key)
            guard let url = URL(string: path), address.itemID(of: url) != nil else { throw SmartPlaylistError.notFound }
            var source = MediaSource(url: url, kind: .url, title: title)
            source.driveID = address.driveID
            return source // stable URI only: the normal player resolves on an explicit Play.
        }
    }
}

private extension String {
    var pathExtensionForSmartPlaylist: String { (self as NSString).pathExtension.lowercased() }
}
