import Foundation

/// Reconcile only the confirmed batch, in the same SQLite transaction as the organizer's media-ID
/// remap. No directory walk, network request or media read. A scan that began before the edit
/// must not publish its now-stale path list over these rows.
enum CatalogOrganizerBridge {
    private static let tokenKey = "library.catalog.organizer-revision.v1"

    static func revision(_ db: SQLiteDatabase) throws -> String? {
        try db.query("SELECT value FROM settings WHERE key=?", [.text(tokenKey)]).first?["value"]?.stringValue
    }

    static func reconcile(_ db: SQLiteDatabase, record: OrganizerRecord, source: [String], destination: [String],
                          previousIDs: [Int64?], libraryOwners: [Int64?]) throws {
        guard db.tableExists("library_catalog_video") else { return }
        let roots = try db.query("""
            SELECT f.id,f.path,f.recursive FROM folders f JOIN library_catalog_root c ON c.folder_id=f.id
            ORDER BY length(f.path) DESC,f.id
            """).compactMap { row -> (Int64, URL, Bool)? in
                guard let id = row["id"]?.intValue, let path = row["path"]?.stringValue else { return nil }
                return (id, URL(fileURLWithPath: path, isDirectory: true), row["recursive"]?.boolValue ?? true)
            }
        guard !roots.isEmpty else { return }
        func owner(_ path: String) -> Int64? {
            guard path.hasPrefix("/") else { return nil } // the recoverable Trash identity is not playable
            let u = URL(fileURLWithPath: path)
            return roots.first { CatalogDisk.wouldListVideo(u, root: $0.1, recursive: $0.2) }?.0
        }
        var touched = false
        for i in destination.indices {
            let old = owner(source[i]), new = owner(destination[i])
            guard old != nil || new != nil else { continue }
            touched = true
            var media = previousIDs[i]
            // A never-indexed, explicitly moved video can enter a visible catalog. Don't create
            // rows for other files in its directory or for an unseen rename within the same root.
            if let wall = new {
                if media == nil, old != new {
                    let u = URL(fileURLWithPath: destination[i]), file = record.steps[i].file
                    let now = Date().timeIntervalSince1970
                    let date = Double(file.modifiedSec) + Double(file.modifiedNano) / 1_000_000_000
                    try db.run("""
                        INSERT INTO media(path,folder_id,title,kind,container,file_size,date_added,date_modified)
                        VALUES(?,?,?,'file',?,?,?,?) ON CONFLICT(path) DO NOTHING
                        """, [.text(destination[i]),libraryOwners[i].map(SQLiteValue.integer) ?? .null,
                              .text(u.deletingPathExtension().lastPathComponent),.text(u.pathExtension.lowercased()),
                              .integer(file.bytes),.real(now),.real(date)])
                    media = try db.scalarInt("SELECT id FROM media WHERE path=?", [.text(destination[i])])
                }
                if let media {
                    try db.run("""
                        INSERT INTO library_catalog_video(media_id,folder_id) VALUES(?,?)
                        ON CONFLICT(media_id) DO UPDATE SET folder_id=excluded.folder_id
                        WHERE library_catalog_video.folder_id<>excluded.folder_id
                        """, [.integer(media),.integer(wall)])
                }
            } else if let media {
                try db.run("DELETE FROM library_catalog_video WHERE media_id=?", [.integer(media)])
            }
        }
        if touched {
            try db.run("INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       [.text(tokenKey), .text(UUID().uuidString)])
        }
    }
}
