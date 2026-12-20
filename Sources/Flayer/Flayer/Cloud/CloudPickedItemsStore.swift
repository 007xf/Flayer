import Foundation

struct CloudPickedItem: Equatable, Sendable {
    let accountKey: String
    let fileID: String
    let name: String
    let mimeType: String
    let size: Int64?
    let version: String?
    let addedAt: Date

    /// The browser's stable natural sort preserves this order for equivalent Finder names.
    static func inSelectionOrder(_ items: [Self]) -> [Self] {
        items.sorted { ($0.addedAt, $0.fileID) < ($1.addedAt, $1.fileID) }
    }
}

/// Google Picker grants remembered by the library. Picks made with history off stay in memory until the session ends.
@MainActor
final class CloudPickedItemsStore {
    static let schema = """
        CREATE TABLE IF NOT EXISTS cloud_item (
            account_key TEXT NOT NULL,
            file_id TEXT NOT NULL,
            name TEXT NOT NULL,
            mime_type TEXT NOT NULL,
            size INTEGER,
            version TEXT,
            added_at REAL NOT NULL,
            PRIMARY KEY (account_key, file_id)
        );
        """

    struct WriteContext: Sendable {
        fileprivate let historyRevision: UInt64
        fileprivate let recordsHistory: Bool
    }

    private let library: MediaLibrary
    private let recordsHistory: @MainActor () -> Bool
    private var removedAccounts: Set<String> = []

    init(library: MediaLibrary, recordsHistory: @escaping @MainActor () -> Bool) {
        self.library = library
        self.recordsHistory = recordsHistory
    }

    func writeContext() -> WriteContext {
        WriteContext(historyRevision: library.historyRevision, recordsHistory: recordsHistory())
    }

    func items(accountKey: String) throws -> [CloudPickedItem] {
        try CloudPickedItem.inSelectionOrder(snapshot(accountKey: accountKey))
    }

    /// A value snapshot: merge persistent and session-only selections on the owning actor, sort off it.
    func snapshot(accountKey: String) throws -> [CloudPickedItem] {
        let rows = try library.database?.query("""
            SELECT file_id, name, mime_type, size, version, added_at FROM cloud_item WHERE account_key = ?
            """, [.text(accountKey)]) ?? []
        var items = library.sessionCloudItems[accountKey] ?? [:]
        for row in rows {
            guard let id = row["file_id"]?.stringValue, items[id] == nil,
                  let name = row["name"]?.stringValue, let mimeType = row["mime_type"]?.stringValue,
                  let added = row["added_at"]?.doubleValue else { continue }
            items[id] = CloudPickedItem(accountKey: accountKey, fileID: id, name: name, mimeType: mimeType,
                                        size: row["size"]?.intValue, version: row["version"]?.stringValue,
                                        addedAt: Date(timeIntervalSince1970: added))
        }
        return Array(items.values)
    }

    /// A clear-history action or removal wins over a file pick whose metadata request was still in flight.
    @discardableResult
    func save(_ picks: [CloudPickedItem], accountKey: String, context: WriteContext) throws -> Int {
        guard context.historyRevision == library.historyRevision, !removedAccounts.contains(accountKey) else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        guard !picks.isEmpty else { return 0 }
        guard context.recordsHistory, recordsHistory(), let database = library.database else {
            for item in picks { library.sessionCloudItems[accountKey, default: [:]][item.fileID] = item }
            return picks.count
        }
        try database.transaction {
            for item in picks {
                try database.run("""
                    INSERT INTO cloud_item (account_key, file_id, name, mime_type, size, version, added_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(account_key, file_id) DO UPDATE SET name = excluded.name, mime_type = excluded.mime_type,
                        size = excluded.size, version = excluded.version
                    """, [.text(accountKey), .text(item.fileID), .text(item.name), .text(item.mimeType),
                           item.size.map(SQLiteValue.integer) ?? .null, item.version.map(SQLiteValue.text) ?? .null,
                           .date(item.addedAt)])
            }
        }
        for item in picks { library.sessionCloudItems[accountKey]?[item.fileID] = nil }
        return picks.count
    }

    func remove(accountKey: String) throws {
        try library.database?.run("DELETE FROM cloud_item WHERE account_key = ?", [.text(accountKey)])
        removedAccounts.insert(accountKey)
        library.sessionCloudItems[accountKey] = nil
    }
}
