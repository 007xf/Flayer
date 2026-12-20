import Foundation

struct SmartPlaylistCursor: Sendable {
    // Opaque and process-local; never write to disk or log it. New service sessions start at page one.
    fileprivate let session: UUID, definition: UUID
    fileprivate let revision: Int64, beforeID: Int64
    fileprivate let asOf: Double
    fileprivate let access: SmartPlaylistAccess
    fileprivate let historyRevision: UInt64
}

/// Construct once per selected account/library. Definitions are user-authored settings, never materialized queues.
/// All writes are short, synchronous on MediaLibrary's owning actor. Rule evaluation runs on the reader actor.
@MainActor
final class SmartPlaylistService {
    static let maxDefinitions = 128
    static let maxPageSize = 100

    private let library: MediaLibrary
    private let reader: SmartPlaylistReader
    private let scope: SmartPlaylistScope
    private let scopeKey: String
    private let current: @MainActor () -> SmartPlaylistAccess?
    private let now: @MainActor () -> Date
    private let session = UUID()
    private var listeners: [UUID: AsyncStream<SmartPlaylistChange>.Continuation] = [:]

    init(library: MediaLibrary, scope: SmartPlaylistScope, current: @escaping @MainActor () -> SmartPlaylistAccess?,
         now: @escaping @MainActor () -> Date = { Date() }) throws {
        self.scopeKey = try scope.validatedKey()
        self.library = library
        self.scope = scope
        self.current = current
        self.now = now
        self.reader = SmartPlaylistReader(url: library.databaseURL)
    }

    private func access() throws -> SmartPlaylistAccess {
        guard let value = current(), value.scope == scope else { throw SmartPlaylistError.scopeChanged }
        guard value.privacy != .privateSession else { throw SmartPlaylistError.privacyRestricted }
        return value
    }

    private func storage<T>(_ operation: (SQLiteDatabase) throws -> T) throws -> T {
        guard let db = library.database else { throw SmartPlaylistError.databaseUnavailable }
        do { return try operation(db) }
        catch let error as SmartPlaylistError { throw error }
        catch { throw SmartPlaylistError.databaseUnavailable }
    }

    private func installed(_ db: SQLiteDatabase) throws -> Bool {
        try db.scalarInt("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='smart_playlist_v1'") == 1
    }

    // Not a manual playlist_items row. Manual save/rename/delete/export cannot overwrite a live rule with the same name.
    private static let schema = """
        CREATE TABLE IF NOT EXISTS smart_playlist_v1 (
            scope TEXT NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL,
            revision INTEGER NOT NULL CHECK(revision > 0), rule BLOB NOT NULL CHECK(length(rule) BETWEEN 1 AND 16384),
            PRIMARY KEY(scope,id), UNIQUE(scope,name_key)
        ) WITHOUT ROWID;
        """

    private static func normalize(_ raw: String) throws -> (name: String, key: String) {
        guard raw.utf8.count <= 512, !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw SmartPlaylistError.invalidName
        }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !name.isEmpty, name.count <= 100, name.utf8.count <= 320 else { throw SmartPlaylistError.invalidName }
        return (name, name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping)
    }

    private func summary(_ row: [String: SQLiteValue]) throws -> SmartPlaylistSummary {
        guard let raw = row["id"]?.stringValue, let id = UUID(uuidString: raw), let name = row["name"]?.stringValue,
              (try? Self.normalize(name).name) == name, case .integer(let revision)? = row["revision"], revision > 0 else {
            throw SmartPlaylistError.corruptDefinition
        }
        return .init(id: id, name: name, revision: revision)
    }

    private func storedRevision(_ id: UUID, in db: SQLiteDatabase) throws -> Int64? {
        guard let row = try db.query("SELECT revision FROM smart_playlist_v1 WHERE scope=? AND id=?",
                                     [.text(scopeKey), .text(id.uuidString)]).first else { return nil }
        guard case .integer(let revision)? = row["revision"], revision > 0 else { throw SmartPlaylistError.corruptDefinition }
        return revision
    }

    func list() throws -> [SmartPlaylistSummary] {
        _ = try access()
        return try storage { db in
            guard try installed(db) else { return [] }
            let rows = try db.query("""
                SELECT id,name,revision FROM smart_playlist_v1 WHERE scope = ? ORDER BY name_key,id LIMIT ?
                """, [.text(scopeKey), .integer(Int64(Self.maxDefinitions + 1))])
            guard rows.count <= Self.maxDefinitions else { throw SmartPlaylistError.corruptDefinition }
            return try rows.map(summary)
        }
    }

    func definition(_ id: UUID) throws -> SmartPlaylistDefinition {
        _ = try access()
        return try storage { db in
            guard try installed(db), let row = try db.query("""
                  SELECT id,name,revision,CASE WHEN typeof(rule)='blob' AND length(rule) BETWEEN 1 AND ? THEN rule END AS payload
                  FROM smart_playlist_v1 WHERE scope = ? AND id = ?
                  """, [.integer(Int64(SmartPlaylistRule.maxBytes)), .text(scopeKey), .text(id.uuidString)]).first else {
                throw SmartPlaylistError.notFound
            }
            guard let data = row["payload"]?.dataValue else { throw SmartPlaylistError.corruptDefinition }
            return .init(summary: try summary(row), rule: try SmartPlaylistRule.decodeStored(data))
        }
    }

    /// Explicit CRUD; no schema migration on launch/read. History off permits removal, not new persistent state.
    @discardableResult
    func save(name: String, rule: SmartPlaylistRule, replacing previous: SmartPlaylistSummary? = nil) throws -> SmartPlaylistSummary {
        guard try access().privacy == .standard else { throw SmartPlaylistError.privacyRestricted }
        let n = try Self.normalize(name)
        _ = try rule.compile(asOf: 0)
        guard let bytes = try? JSONEncoder().encode(rule), bytes.count <= SmartPlaylistRule.maxBytes else {
            throw SmartPlaylistError.invalidRule
        }
        let result = try storage { db in
            try db.transaction {
                try db.execute(Self.schema)
                let id = previous?.id ?? UUID()
                let owner = SQLiteValue.text(scopeKey), rawID = SQLiteValue.text(id.uuidString)
                let revision: Int64
                if let previous {
                    guard let stored = try storedRevision(id, in: db)
                    else { throw SmartPlaylistError.notFound }
                    guard stored == previous.revision, stored < Int64.max else { throw SmartPlaylistError.revisionConflict }
                    revision = stored + 1
                } else {
                    guard (try db.scalarInt("SELECT COUNT(*) FROM smart_playlist_v1 WHERE scope=?", [owner]) ?? 0) < Self.maxDefinitions
                    else { throw SmartPlaylistError.capacity }
                    revision = 1
                }
                guard try db.scalarInt("SELECT 1 FROM smart_playlist_v1 WHERE scope=? AND name_key=? AND id<>?",
                                       [owner, .text(n.key), rawID]) == nil else { throw SmartPlaylistError.duplicateName }
                try db.run("""
                    INSERT INTO smart_playlist_v1(scope,id,name,name_key,revision,rule) VALUES(?,?,?,?,?,?)
                    ON CONFLICT(scope,id) DO UPDATE SET name=excluded.name, name_key=excluded.name_key,
                        revision=excluded.revision, rule=excluded.rule
                    """, [owner, rawID, .text(n.name), .text(n.key), .integer(revision), .blob(bytes)])
                return SmartPlaylistSummary(id: id, name: n.name, revision: revision)
            }
        }
        changed()
        return result
    }

    func remove(_ previous: SmartPlaylistSummary) throws {
        _ = try access()
        try storage { db in
            guard try installed(db) else { throw SmartPlaylistError.notFound }
            try db.transaction {
                let key: [SQLiteValue] = [.text(scopeKey), .text(previous.id.uuidString)]
                guard let revision = try storedRevision(previous.id, in: db)
                else { throw SmartPlaylistError.notFound }
                guard previous.revision == revision else { throw SmartPlaylistError.revisionConflict }
                try db.run("DELETE FROM smart_playlist_v1 WHERE scope=? AND id=?", key)
            }
        }
        changed()
    }

    /// Success never relies on membership from a prior page. Scope, clear-history, cancellation and concurrent edits
    /// are checked again after crossing the actor boundary, before a result can become visible.
    private func recheck(_ expected: SmartPlaylistAccess, _ revision: UInt64, _ definition: SmartPlaylistSummary) throws {
        guard !Task.isCancelled else { throw SmartPlaylistError.cancelled }
        guard try access() == expected, library.historyRevision == revision else { throw SmartPlaylistError.staleCursor }
        let stored = try storage { db in
            try storedRevision(definition.id, in: db)
        }
        guard stored == definition.revision else { throw SmartPlaylistError.staleCursor }
    }

    func page(_ id: UUID, after cursor: SmartPlaylistCursor? = nil, limit: Int = 50) async throws -> SmartPlaylistPage {
        guard (1...Self.maxPageSize).contains(limit) else { throw SmartPlaylistError.invalidPage }
        guard !Task.isCancelled else { throw SmartPlaylistError.cancelled }
        let context = try access(), revision = library.historyRevision, def = try definition(id)
        if let c = cursor {
            guard c.session == session, c.definition == id, c.revision == def.summary.revision, c.beforeID > 0,
                  c.access == context, c.historyRevision == revision else { throw SmartPlaylistError.staleCursor }
        }
        let anchor = cursor?.asOf ?? now().timeIntervalSince1970
        let rows: [SmartPlaylistMatch]
        do { rows = try await reader.matches(def.rule, access: context, beforeID: cursor?.beforeID, limit: limit, asOf: anchor) }
        catch is CancellationError { throw SmartPlaylistError.cancelled }
        catch let error as SmartPlaylistError { throw error }
        catch { throw SmartPlaylistError.databaseUnavailable }
        try recheck(context, revision, def.summary)
        let items = Array(rows.prefix(limit))
        let next = rows.count > limit ? items.last.map {
            SmartPlaylistCursor(session: session, definition: id, revision: def.summary.revision, beforeID: $0.id,
                                asOf: anchor, access: context, historyRevision: revision)
        } : nil
        return .init(items: items, next: next)
    }

    func playbackSource(in id: UUID, for mediaID: Int64) async throws -> MediaSource {
        guard !Task.isCancelled else { throw SmartPlaylistError.cancelled }
        let context = try access(), revision = library.historyRevision, def = try definition(id)
        let source: MediaSource
        do { source = try await reader.source(def.rule, mediaID: mediaID, access: context, asOf: now().timeIntervalSince1970) }
        catch is CancellationError { throw SmartPlaylistError.cancelled }
        catch let error as SmartPlaylistError { throw error }
        catch { throw SmartPlaylistError.databaseUnavailable }
        try recheck(context, revision, def.summary)
        return source
    }

    private func changed() {
        for listener in listeners.values { listener.yield(.definitionsChanged) }
    }

    func changes() throws -> AsyncStream<SmartPlaylistChange> {
        _ = try access()
        let id = UUID(), changes = library.watchStateChanges()
        let (stream, continuation) = AsyncStream.makeStream(of: SmartPlaylistChange.self, bufferingPolicy: .bufferingNewest(1))
        listeners[id] = continuation
        continuation.yield(.refresh)
        let relay = Task { @MainActor [weak self] in
            for await _ in changes {
                guard !Task.isCancelled, let self, (try? self.access()) != nil else { break }
                continuation.yield(.libraryChanged)
            }
            continuation.finish()
        }
        continuation.onTermination = { [weak self] _ in
            relay.cancel()
            Task { @MainActor in self?.listeners[id] = nil }
        }
        return stream
    }

    deinit {
        for listener in listeners.values { listener.finish() }
    }
}

extension FlayerSession {
    /// Production entry. The frontend supplies its selection/session generation; it cannot override system history-off
    /// or select a removed/disconnected account. Opening, selecting, listing and resolving never contacts the network.
    func smartPlaylists(for scope: SmartPlaylistScope, selection: @escaping @MainActor () -> SmartPlaylistAccess?) throws -> SmartPlaylistService {
        try SmartPlaylistService(library: controller.library, scope: scope, current: { [weak self] in
            guard let self, let selected = selection(), selected.scope == scope else { return nil }
            if case .cloud(let ref) = scope {
                guard self.cloudAccounts?.accounts.contains(where: { $0.id == ref.key && $0.service == ref.service && $0.state == .connected }) == true
                else { return nil }
            }
            let mode: SmartPlaylistPrivacy = selected.privacy == .privateSession ? .privateSession :
                (self.controller.configuration.persistHistory ? selected.privacy : .historyOff)
            return SmartPlaylistAccess(scope: scope, privacy: mode, generation: selected.generation)
        })
    }
}
