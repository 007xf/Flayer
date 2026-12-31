import Foundation

/// Only this projection is persisted. In particular a caller cannot write a hydrated
/// media ID, artwork cache path, resume position, play date, favorite or live URL back
/// to the cinema tables. Aliases are SQL lookup keys, never playback fallbacks.
private struct CinemaRecord: Codable {
    var relativePath = ""
    var title = ""
    var year: Int?
    var season: Int?
    var episode: Int?
    var isFilm: Bool?
    var category: CinemaMediaCategory?
    var genres: [CinemaGenre] = []
    var providerID: String?
    var identityKey: String?
    var remoteURL: URL?
    var aliases: [String] = []
    var vod: CinemaVodSnapshot?
    var creator: CinemaCreatorSnapshot?

    init(_ entry: CinemaEntry, source: CinemaSource?, previous: Self?) throws {
        guard CinemaPath.identifier(entry.id), entry.addedAt.timeIntervalSince1970.isFinite else {
            throw CinemaError.invalidEntry
        }
        if let value = entry.vod {
            let clean = CinemaVodSnapshot(
                titleKey: value.titleKey, title: value.title, year: value.year, season: value.season,
                isFilm: value.isFilm, posterURL: value.posterURL, overview: value.overview,
                remarks: value.remarks, typeName: value.typeName, area: value.area, actors: value.actors,
                director: value.director, preferredSourceID: value.preferredSourceID,
                preferredSourceName: value.preferredSourceName, vodID: value.vodID, episodeCount: value.episodeCount
            )
            guard source == nil, entry.creator == nil, !clean.titleKey.isEmpty, !clean.title.isEmpty,
                  entry.id == CinemaEntry.vod(clean).id else { throw CinemaError.invalidEntry }
            vod = clean
            return
        }
        if let value = entry.creator {
            let clean = CinemaCreatorSnapshot(
                feedID: value.feedID, feedName: value.feedName, itemID: value.itemID,
                title: value.title, date: value.date, hasMedia: value.hasMedia,
                canOpenOriginal: value.canOpenOriginal
            )
            guard source == nil, !clean.itemID.isEmpty, !clean.title.isEmpty,
                  entry.id == CinemaEntry.creator(clean).id else { throw CinemaError.invalidEntry }
            creator = clean
            return
        }
        guard let source, entry.sourceID == source.id, CinemaPath.relative(entry.relativePath),
              CatalogDisk.isVideo(URL(fileURLWithPath: entry.relativePath, isDirectory: false)),
              let safeTitle = CinemaMetadata.text(entry.title) else { throw CinemaError.invalidEntry }
        relativePath = entry.relativePath
        title = safeTitle
        year = entry.year
        season = entry.season
        episode = entry.episode
        isFilm = entry.isFilm
        category = entry.category
        genres = entry.genres.prefix(32).compactMap {
            CinemaMetadata.text($0.rawValue, limit: 64).map { CinemaGenre($0) }
        }
        providerID = CinemaMetadata.text(entry.providerID)
        identityKey = CinemaMetadata.text(entry.identityKey)
        if source.kind.isRemote {
            guard let url = entry.stableURL, CinemaPath.remote(url, kind: source.kind),
                  CinemaMetadata.text(entry.relativePath, limit: 8192) == entry.relativePath else {
                throw CinemaError.unsafePath
            }
            if !source.path.isEmpty {
                guard let root = URL(string: source.path), CinemaPath.contains(url, in: root, kind: source.kind) else {
                    throw CinemaError.unsafePath
                }
            }
            remoteURL = url
        } else if source.kind == .removableVolume {
            if let url = entry.stableURL {
                guard let parts = CatalogDisk.components(url),
                      Array(parts.suffix(relativePath.split(separator: "/").count))
                        == relativePath.split(separator: "/").map(String.init) else { throw CinemaError.unsafePath }
                aliases = [url.path]
            }
            for path in previous?.aliases ?? [] where !aliases.contains(path) && aliases.count < 4 {
                aliases.append(path)
            }
        } else if let url = entry.stableURL {
            let root = try CinemaPath.localRoot(source.path)
            guard CatalogDisk.relative(url, to: root)?.joined(separator: "/") == relativePath else {
                throw CinemaError.unsafePath
            }
        }
    }

    func materialize(id: String, addedAt: Date, source: CinemaSource?, folder: URL?) throws -> CinemaEntry {
        if let vod {
            var entry = CinemaEntry.vod(vod)
            entry.addedAt = addedAt
            guard entry.id == id, source == nil, CinemaMetadata.poster(vod.posterURL) == vod.posterURL else {
                throw CinemaError.invalidRecord
            }
            return entry
        }
        if let creator {
            var entry = CinemaEntry.creator(creator)
            entry.addedAt = addedAt
            guard entry.id == id, source == nil else { throw CinemaError.invalidRecord }
            return entry
        }
        guard let source, CinemaPath.relative(relativePath) else { throw CinemaError.invalidRecord }
        let url: URL?
        if source.kind.isRemote {
            guard let remoteURL, CinemaPath.remote(remoteURL, kind: source.kind) else { throw CinemaError.invalidRecord }
            url = remoteURL
        } else {
            url = folder?.appendingPathComponent(relativePath, isDirectory: false)
        }
        var entry = CinemaEntry(id: id, sourceID: source.id, relativePath: relativePath, title: title,
                                year: year, season: season, episode: episode, isFilm: isFilm, category: category,
                                genres: genres, isAvailable: source.isOnline && url != nil, addedAt: addedAt,
                                providerID: providerID, identityKey: identityKey, stableURL: url)
        if !entry.isAvailable && source.kind == .removableVolume {
            entry.availability = .offlineVolume(volumeName: source.volumeName ?? source.name)
        }
        return entry
    }
}

/// Use a dedicated connection in production. Injected SQLiteDatabase instances
/// remain caller-owned. Every operation on this instance is serialized by withLock.
final class CinemaStore: @unchecked Sendable {
    private let db: SQLiteDatabase
    private let resolver: CinemaVolumeResolver
    private let directories: ArtworkDirectories
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private static let batchSize = 200
    private static let maxSources = 4_096
    private static let maxRows = 100_000
    private typealias Row = [String: SQLiteValue]

    init(database: SQLiteDatabase, volumeResolver: CinemaVolumeResolver = .init(),
         artworkDirectories: ArtworkDirectories? = nil) throws {
        db = database
        resolver = volumeResolver
        directories = artworkDirectories ?? .beside(databaseURL: URL(fileURLWithPath: database.path))
        if !database.openedForReading {
            try database.withLock { try CinemaSchema.migrate(database) }
        }
    }

    convenience init(path: String, volumeResolver: CinemaVolumeResolver = .init(),
                     artworkDirectories: ArtworkDirectories? = nil) throws {
        try self.init(database: SQLiteDatabase(path: path), volumeResolver: volumeResolver, artworkDirectories: artworkDirectories)
    }

    private func decode<T: Decodable>(_ row: Row, as type: T.Type) throws -> T {
        guard let data = row["payload"]?.dataValue, data.count <= 131_072 else { throw CinemaError.invalidRecord }
        return try decoder.decode(type, from: data)
    }

    private func payload<T: Encodable>(_ value: T) throws -> SQLiteValue {
        let data = try encoder.encode(value)
        guard data.count <= 131_072 else { throw CinemaError.invalidRecord }
        return .blob(data)
    }

    private func source(_ row: Row) throws -> CinemaSource {
        var result = try decode(row, as: CinemaSource.self)
        guard result.id == row["id"]?.stringValue else { throw CinemaError.invalidRecord }
        try CinemaPath.validate(result)
        result.isOnline = row["online"]?.boolValue == true
        return result
    }

    private func storedSource(id: String) throws -> CinemaSource? {
        try db.query("SELECT * FROM cinema_source WHERE id=?", [.text(id)]).first.map(source)
    }

    private func allSources() throws -> [CinemaSource] {
        let rows = try db.query("SELECT * FROM cinema_source ORDER BY id LIMIT \(Self.maxSources + 1)")
        guard rows.count <= Self.maxSources else { throw CinemaError.scanLimitExceeded }
        return try rows.map(source)
    }

    /// Probe only the primary-key index once per transaction. Check the final
    /// generation, not the temporary overlap of old and new rows during a rescan.
    /// Hidden entries count too, so restoring all can never overflow the reader.
    private func checkCapacity(_ table: String, key: String, limit: Int = maxRows) throws {
        if try db.scalarInt("SELECT 1 FROM \(table) ORDER BY \(key) LIMIT 1 OFFSET ?", [.integer(Int64(limit))]) != nil {
            throw CinemaError.scanLimitExceeded
        }
    }

    func sources() throws -> [CinemaSource] { try db.withLock { try allSources() } }

    private func sameRoot(_ a: CinemaSource, _ b: CinemaSource) -> Bool {
        a.id == b.id && a.kind == b.kind && a.path == b.path && a.volumeUUID == b.volumeUUID
            && a.shareID == b.shareID && a.itemID == b.itemID
    }

    private func sameRegistration(_ a: CinemaSource, _ b: CinemaSource) -> Bool {
        sameRoot(a, b) && a.registrationID == b.registrationID
    }

    private func sameScan(_ a: CinemaSource, _ b: CinemaSource) -> Bool {
        sameRegistration(a, b) && a.lastScannedAt == b.lastScannedAt
    }

    @discardableResult
    func upsertSource(_ source: CinemaSource) throws -> CinemaSource {
        try CinemaPath.validate(source)
        return try db.withLock {
            try db.transaction {
                let previous = try storedSource(id: source.id)
                if let previous, !sameRoot(previous, source) { throw CinemaError.staleSource }
                // A metadata-only edit must not rotate the registration or reset its scan.
                var saved = source
                saved.registrationID = previous == nil ? UUID() : previous?.registrationID
                saved.lastScannedAt = previous?.lastScannedAt
                try db.run("""
                    INSERT INTO cinema_source(id,payload,online) VALUES(?,?,?)
                    ON CONFLICT(id) DO UPDATE SET payload=excluded.payload,online=excluded.online
                    """, [.text(source.id), try payload(saved), .integer(source.isOnline ? 1 : 0)])
                try checkCapacity("cinema_source", key: "id", limit: Self.maxSources)
                return saved
            }
        }
    }

    /// Removing an index source never touches media, history, bookmarks, artwork or files.
    func removeSource(id: String) throws {
        try db.withLock { _ = try db.run("DELETE FROM cinema_source WHERE id=?", [.text(id)]) }
    }

    /// Anchor a scan to durable state, not a stale UI row or the start of an all-source loop.
    func scanSnapshot(for source: CinemaSource) throws -> CinemaSource {
        try db.withLock {
            guard let current = try storedSource(id: source.id), sameRegistration(current, source) else {
                throw CinemaError.staleSource
            }
            return current
        }
    }

    func scanSnapshotIsCurrent(_ snapshot: CinemaSource) throws -> Bool {
        try db.withLock {
            guard let current = try storedSource(id: snapshot.id) else { return false }
            return sameScan(current, snapshot)
        }
    }

    func setOnline(_ online: Bool, sourceID: String, matching snapshot: CinemaSource? = nil) throws {
        try db.withLock {
            try db.transaction {
                if let snapshot {
                    try Task.checkCancellation()
                    guard let current = try storedSource(id: sourceID), sameScan(current, snapshot) else {
                        throw CinemaError.staleSource
                    }
                }
                guard try db.run("UPDATE cinema_source SET online=? WHERE id=?", [.integer(online ? 1 : 0), .text(sourceID)]) == 1
                else { throw CinemaError.staleSource }
                // Matching-snapshot updates are part of a scan and must roll back on cancellation.
                if snapshot != nil { try Task.checkCancellation() }
            }
        }
    }

    /// Count of visible (not excluded), non-manual entries belonging to `sourceID`.
    func visibleScannedEntryCount(for sourceID: String) throws -> Int {
        try db.withLock {
            let count = try db.scalarInt("""
                SELECT count(*) FROM cinema_entry e
                WHERE e.source_id=? AND e.manual=0
                AND NOT EXISTS(SELECT 1 FROM cinema_exclusion x WHERE x.entry_id=e.id)
                """, [.text(sourceID)])
            return Int(count ?? 0)
        }
    }

    /// Seed badges without a full snapshot, volume resolution, artwork, history or a scan.
    /// Only VOD and creator metadata can be manually curated without an owning source.
    func curatedMembership() throws -> (vod: Set<String>, creators: Set<String>) {
        try db.withLock {
            let rows = try db.prepare("""
                SELECT e.id,e.payload FROM cinema_entry e
                WHERE e.source_id IS NULL AND e.manual=1
                AND NOT EXISTS(SELECT 1 FROM cinema_exclusion x WHERE x.entry_id=e.id)
                LIMIT \(Self.maxRows + 1)
                """)
            var vod = Set<String>(), creators = Set<String>(), count = 0
            while try rows.step() {
                count += 1
                guard count <= Self.maxRows else { throw CinemaError.scanLimitExceeded }
                let row = rows.row
                guard let id = row["id"]?.stringValue else { throw CinemaError.invalidRecord }
                let record = try decode(row, as: CinemaRecord.self)
                let entry = try record.materialize(id: id, addedAt: .distantPast, source: nil, folder: nil)
                if let key = entry.vod?.titleKey { vod.insert(key) }
                if let creator = entry.creator { creators.insert("\(creator.feedID.uuidString):\(creator.itemID)") }
            }
            return (vod, creators)
        }
    }

    func addManualEntry(_ entry: CinemaEntry) throws {
        try db.withLock {
            try db.transaction {
                let owner = try entry.sourceID.map { id -> CinemaSource in
                    guard let source = try storedSource(id: id) else { throw CinemaError.invalidSource }
                    return source
                }
                try write([entry], source: owner, manual: true, generation: "")
                try db.run("DELETE FROM cinema_exclusion WHERE entry_id=?", [.text(entry.id)])
                try checkCapacity("cinema_entry", key: "id")
            }
        }
    }

    func removeManualEntry(id: String) throws {
        try db.withLock {
            try db.transaction {
                guard try db.run("DELETE FROM cinema_entry WHERE id=? AND manual=1", [.text(id)]) == 1 else {
                    throw CinemaError.invalidEntry
                }
                try db.run("INSERT OR IGNORE INTO cinema_exclusion(entry_id) VALUES(?)", [.text(id)])
                try checkCapacity("cinema_exclusion", key: "entry_id")
            }
        }
    }

    func exclude(entryID: String) throws {
        guard CinemaPath.identifier(entryID) else { throw CinemaError.invalidEntry }
        try db.withLock {
            try db.transaction {
                try db.run("INSERT OR IGNORE INTO cinema_exclusion(entry_id) VALUES(?)", [.text(entryID)])
                try checkCapacity("cinema_exclusion", key: "entry_id")
            }
        }
    }

    func restore(entryID: String) throws {
        try db.withLock { _ = try db.run("DELETE FROM cinema_exclusion WHERE entry_id=?", [.text(entryID)]) }
    }

    func restoreExcluded(entryID: String) throws {
        try restore(entryID: entryID)
    }

    func restoreAllExcluded() throws {
        try db.withLock { _ = try db.run("DELETE FROM cinema_exclusion") }
    }

    /// Unified removal for UI callers: deletes manual entries (VOD, Creator, single files) and records
    /// a durable exclusion tombstone so scanned entries are never resurrected on rescan. Never deletes files.
    func removeEntry(id: String) throws {
        try removeEntries(ids: [id])
    }

    /// Removing an entire series or collection is one all-or-nothing change.
    func removeEntries(ids: [String]) throws {
        guard ids.count <= Self.maxRows, ids.allSatisfy(CinemaPath.identifier) else { throw CinemaError.invalidEntry }
        try db.withLock {
            try db.transaction {
                let remove = try db.prepare("DELETE FROM cinema_entry WHERE id=? AND manual=1")
                let exclude = try db.prepare("INSERT OR IGNORE INTO cinema_exclusion(entry_id) VALUES(?)")
                for id in ids {
                    try Task.checkCancellation()
                    try remove.bind([.text(id)])
                    _ = try remove.step()
                    try exclude.bind([.text(id)])
                    _ = try exclude.step()
                }
                try checkCapacity("cinema_exclusion", key: "entry_id")
                try Task.checkCancellation()
            }
        }
    }

    /// Returns scanned entries currently hidden by an exclusion tombstone so the user can inspect and restore them.
    func excludedEntries() throws -> [CinemaEntry] {
        try db.withLock {
            let owners = Dictionary(try allSources().map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
            let rows = try db.query("""
                SELECT e.id,e.source_id,e.added_at,e.payload FROM cinema_entry e
                JOIN cinema_exclusion x ON x.entry_id=e.id
                ORDER BY e.added_at DESC,e.id LIMIT 4096
                """)
            return try rows.compactMap { row in
                guard let id = row["id"]?.stringValue, let date = row["added_at"]?.doubleValue else { return nil }
                let ownerID = row["source_id"]?.stringValue
                let record = try decode(row, as: CinemaRecord.self)
                return try? record.materialize(id: id, addedAt: Date(timeIntervalSince1970: date),
                                               source: ownerID.flatMap { owners[$0] }, folder: nil)
            }
        }
    }

    func preference(forTitleID titleID: String) throws -> CinemaTitlePreference? {
        try db.withLock {
            guard let row = try db.query("SELECT title_id,payload FROM cinema_title_pref WHERE title_id=?", [.text(titleID)]).first else {
                return nil
            }
            let pref = try decode(row, as: CinemaTitlePreference.self)
            guard pref.titleID == titleID else { throw CinemaError.invalidRecord }
            return pref
        }
    }

    func setPreference(_ preference: CinemaTitlePreference) throws {
        guard CinemaMetadata.text(preference.titleID, limit: 2048) == preference.titleID,
              preference.tags.count <= 64, preference.tags.allSatisfy({ CinemaMetadata.text($0, limit: 128) == $0 })
        else { throw CinemaError.invalidEntry }
        try db.withLock {
            try db.transaction {
                try db.run("""
                    INSERT INTO cinema_title_pref(title_id,payload) VALUES(?,?)
                    ON CONFLICT(title_id) DO UPDATE SET payload=excluded.payload
                    """, [.text(preference.titleID), try payload(preference)])
                try checkCapacity("cinema_title_pref", key: "title_id")
            }
        }
    }


    /// Reconcile only visible titles (including folded members), never an absent source.
    /// The generation also handles a remove/re-add between consecutive snapshots. For
    /// legacy exclusions, remember the current generation when we first observe it.
    func reconcileFavoriteExclusions(in titles: [CinemaTitle], preferences: [String: CinemaTitlePreference]) throws {
        guard preferences.values.contains(where: { $0.excludesFavoriteFromMyList == true }) else { return }
        var updates: [CinemaTitlePreference] = []
        func collect(_ title: CinemaTitle) {
            guard var pref = preferences[title.id], pref.excludesFavoriteFromMyList == true else { return }
            if pref.exclusion(for: title) == nil {
                pref.excludesFavoriteFromMyList = nil
                pref.excludedThroughFavoriteID = nil
            } else if pref.excludedThroughFavoriteID == nil, let current = title.latestFavoriteID {
                pref.excludedThroughFavoriteID = current
            } else {
                return
            }
            updates.append(pref)
        }
        for title in titles {
            collect(title)
            for member in title.memberFilms { collect(member) }
        }
        guard !updates.isEmpty else { return }
        try db.withLock {
            try db.transaction {
                for pref in updates {
                    try Task.checkCancellation()
                    // Do not replace a later list, category or tag edit from another session.
                    guard let row = try db.query("SELECT payload FROM cinema_title_pref WHERE title_id=?",
                                                [.text(pref.titleID)]).first,
                          try decode(row, as: CinemaTitlePreference.self) == preferences[pref.titleID] else { continue }
                    try db.run("UPDATE cinema_title_pref SET payload=? WHERE title_id=?",
                               [try payload(pref), .text(pref.titleID)])
                }
            }
        }
    }

    /// A complete generation is substituted atomically. Failed, cancelled and
    /// ambiguous empty network/USB scans never prune the last successful listing.
    /// Reconcile one generation; preserve missed subtrees, unrepresentable paths and their known source-scoped IDs.
    @discardableResult
    func commit(_ result: CinemaScanResult, for source: CinemaSource, requiringUnchangedScan: Bool = false) throws -> CinemaCommitOutcome {
        try Task.checkCancellation()
        try CinemaPath.validate(source)
        guard result.entries.count <= CinemaScanner.hardEntryLimit else { throw CinemaError.scanLimitExceeded }
        // An empty path among the missed ones is an error, never "keep all".
        guard result.missedPaths.allSatisfy({ !$0.components.isEmpty }),
              result.preservedSkippedPaths.allSatisfy({ !$0.isEmpty }), result.preservedDescendantsOf.allSatisfy({ !$0.isEmpty }) else {
            throw CinemaError.invalidEntry
        }
        if result.entries.isEmpty && result.missedPaths.isEmpty && source.kind != .localFolder {
            throw CinemaError.emptyScan
        }
        // Build once before taking the database lock; stale rows probe only their component prefixes.
        let missedPrefixes = Set(result.missedPaths.map(\.components))
        let skippedPrefixes = Set(result.preservedSkippedPaths)
        let hasProtection = !missedPrefixes.isEmpty || !skippedPrefixes.isEmpty || !result.preservedSkippedIDs.isEmpty || !result.preservedDescendantsOf.isEmpty
        let onlineValue: Int64 = result.sourceIsOnline ? 1 : 0
        let generation = UUID().uuidString
        var keptEntries = 0
        try db.withLock {
            try db.transaction {
                guard var current = try storedSource(id: source.id), sameRoot(current, source),
                      !requiringUnchangedScan || sameScan(current, source) else {
                    throw CinemaError.staleSource
                }
                // Nothing found and paths missed on non-local sources: nothing is written and nothing removed.
                // The outcome is partial either way; the online flag still reflects the drive at the end.
                if result.entries.isEmpty && !result.missedPaths.isEmpty && source.kind != .localFolder {
                    let rows = try db.prepare("""
                        SELECT e.payload,
                               EXISTS(SELECT 1 FROM cinema_exclusion x WHERE x.entry_id=e.id) AS excluded
                        FROM cinema_entry e
                        WHERE e.source_id=? AND e.manual=0
                        """)
                    try rows.bind([.text(source.id)])
                    while try rows.step() {
                        try Task.checkCancellation()
                        guard rows.row["excluded"]?.boolValue != true,
                              let record = try? decode(rows.row, as: CinemaRecord.self) else { continue }
                        let comps = CinemaPath.scalarComponents(record.relativePath)
                        if CinemaPath.containsProtectedPrefix(comps, in: missedPrefixes) {
                            keptEntries += 1
                        }
                    }
                    // Advance the source's scan fence even when no catalogue row is written or removed.
                    current.lastScannedAt = nextScanDate(after: current.lastScannedAt)
                    try db.run("UPDATE cinema_source SET online=?,payload=? WHERE id=?",
                               [.integer(onlineValue), try payload(current), .text(source.id)])
                    try Task.checkCancellation()
                    return
                }

                try write(result.entries, source: current, manual: false, generation: generation)
                try Task.checkCancellation()

                if !hasProtection {
                    // Without missed paths: exactly the statements of today.
                    try db.run("DELETE FROM cinema_entry WHERE source_id=? AND manual=0 AND generation<>?",
                               [.text(source.id), .text(generation)])
                } else {
                    let stale = try db.prepare("""
                        SELECT e.id, e.payload,
                               EXISTS(SELECT 1 FROM cinema_exclusion x WHERE x.entry_id=e.id) AS excluded
                        FROM cinema_entry e
                        WHERE e.source_id=? AND e.manual=0 AND e.generation<>?
                        """)
                    try stale.bind([.text(source.id), .text(generation)])
                    var toDelete: [String] = []
                    while try stale.step() {
                        try Task.checkCancellation()
                        guard let id = stale.row["id"]?.stringValue else { throw CinemaError.invalidRecord }
                        guard let record = try? decode(stale.row, as: CinemaRecord.self) else {
                            // A row whose payload cannot be read is removed as today.
                            toDelete.append(id)
                            continue
                        }
                        let comps = CinemaPath.scalarComponents(record.relativePath)
                        if CinemaPath.containsProtectedPrefix(comps, in: missedPrefixes) {
                            if stale.row["excluded"]?.boolValue != true { keptEntries += 1 }
                        } else if result.preservedSkippedIDs.contains(id)
                            || CinemaPath.containsProtectedPrefix(comps, in: skippedPrefixes)
                            || CinemaPath.containsProtectedPrefix(comps, in: result.preservedDescendantsOf, strict: true) {
                            // Individually skipped rows are retained, not counted as a failed folder.
                        } else {
                            toDelete.append(id)
                        }
                    }
                    if !toDelete.isEmpty {
                        let deleteStmt = try db.prepare("DELETE FROM cinema_entry WHERE id=? AND source_id=? AND manual=0 AND generation<>?")
                        for id in toDelete {
                            try Task.checkCancellation()
                            try deleteStmt.bind([.text(id), .text(source.id), .text(generation)])
                            _ = try deleteStmt.step()
                        }
                    }
                }

                try checkCapacity("cinema_entry", key: "id")
                current.lastScannedAt = nextScanDate(after: current.lastScannedAt)
                try db.run("UPDATE cinema_source SET online=?,payload=? WHERE id=?",
                           [.integer(onlineValue), try payload(current), .text(source.id)])
                try Task.checkCancellation()
            }
        }
        return CinemaCommitOutcome(keptEntries: keptEntries)
    }

    private func nextScanDate(after previous: Date?) -> Date {
        let now = Date()
        // The durable scan fence must advance even when a wall-clock adjustment repeats an old timestamp.
        if let previous, now <= previous {
            return Date(timeIntervalSinceReferenceDate: previous.timeIntervalSinceReferenceDate.nextUp)
        }
        return now
    }

    private func write(_ entries: [CinemaEntry], source: CinemaSource?, manual: Bool, generation: String) throws {
        let statement = try db.prepare("""
            INSERT INTO cinema_entry(id,source_id,manual,added_at,generation,payload) VALUES(?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET manual=MAX(cinema_entry.manual,excluded.manual),
                generation=excluded.generation,payload=excluded.payload
            WHERE cinema_entry.source_id IS excluded.source_id
            """)
        var ids = Set<String>()
        for start in stride(from: 0, to: entries.count, by: Self.batchSize) {
            let batch = entries[start..<min(entries.count, start + Self.batchSize)]
            var previous: [String: CinemaRecord] = [:]
            if source?.kind == .removableVolume {
                let marks = Array(repeating: "?", count: batch.count).joined(separator: ",")
                for row in try db.query("SELECT id,payload FROM cinema_entry WHERE id IN (\(marks))", batch.map { .text($0.id) }) {
                    if let id = row["id"]?.stringValue { previous[id] = try decode(row, as: CinemaRecord.self) }
                }
            }
            for entry in batch {
                try Task.checkCancellation()
                guard entry.sourceID == source?.id, ids.insert(entry.id).inserted else { throw CinemaError.invalidEntry }
                let record = try CinemaRecord(entry, source: source, previous: previous[entry.id])
                try statement.bind([.text(entry.id), entry.sourceID.map(SQLiteValue.text) ?? .null,
                                    .integer(manual ? 1 : 0), .date(entry.addedAt), .text(generation), try payload(record)])
                _ = try statement.step()
                guard db.changes == 1 else { throw CinemaError.invalidEntry }
            }
        }
    }

    /// Inspect only stored ownership: no resolver, mount probe, drive listing, artwork or frame reads.
    /// For providers with opaque item IDs only membership in an exactly registered folder is knowable.
    func newestStillEntries(in folder: URL, limit: Int = 60, sourceID: String? = nil) throws -> [CinemaEntry] {
        guard limit > 0, folder.user == nil, folder.password == nil, folder.query == nil, folder.fragment == nil else { return [] }
        let path = folder.isFileURL ? folder.standardizedFileURL.path : folder.absoluteString
        let root = path.hasSuffix("/") ? String(path.dropLast()) : path
        // Resolve removable sources once, using the cinema's UUID-based mount snapshot. Never
        // use a previously stored absolute alias. As in loadCatalog, take the mount snapshot
        // outside the database lock. The transient roots map is never written to disk.
        let removableSources = folder.isFileURL ? try sources().filter { $0.kind == .removableVolume } : []
        let volumes = removableSources.isEmpty ? [] : resolver.mountedVolumes()
        var mountedRoots: [String: String] = [:]
        for source in removableSources {
            if let resolved = try? resolver.resolve(source, volumes: volumes) {
                mountedRoots[source.id] = resolved.standardizedFileURL.path
            }
        }
        let rootsJSON = String(decoding: try JSONEncoder().encode(mountedRoots), as: UTF8.self)
        let kinds: String
        let predicate: String
        var args: [SQLiteValue]
        if folder.isFileURL {
            kinds = "('localFolder','mountedShare','removableVolume')"
            // NULL for any absent/ambiguous UUID: instr(NULL, ...) cannot pass the predicate.
            predicate = "instr(rtrim(CASE WHEN kind='removableVolume' THEN mounted_root ELSE source_path END,'/') || '/' || relative_path, ?) = 1"
            args = [.text(root + "/")]
        } else if ["http", "https"].contains(folder.scheme?.lowercased() ?? ""), folder.host != nil {
            kinds = "('webDAV','quarkFS')"
            predicate = "(instr(remote_url, ?) = 1 OR rtrim(source_path,'/') = ?)"
            args = [.text(root + "/"), .text(root)]
        } else if [CloudService.googleDrive.urlScheme, CloudService.oneDrive.urlScheme].contains(folder.scheme ?? "") {
            kinds = "('googleDrive','oneDrive')"
            predicate = "rtrim(source_path,'/') = ?"
            args = [.text(root)]
        } else { return [] }
        let ownerFilter = sourceID == nil ? "" : " AND share_id = ?"
        if let sourceID { args.append(.text(sourceID)) }
        args.insert(.text(rootsJSON), at: 0)
        args.append(.integer(Int64(min(limit, 60))))
        return try db.withLock {
            let rows = try db.query("""
                SELECT * FROM (
                    SELECT e.id,e.added_at,e.payload,s.id AS sid,s.payload AS sp,s.online,m.value AS mounted_root,
                           json_extract(CAST(s.payload AS TEXT),'$.kind') AS kind,
                           json_extract(CAST(s.payload AS TEXT),'$.path') AS source_path,
                           json_extract(CAST(s.payload AS TEXT),'$.shareID') AS share_id,
                           json_extract(CAST(e.payload AS TEXT),'$.relativePath') AS relative_path,
                           json_extract(CAST(e.payload AS TEXT),'$.remoteURL') AS remote_url
                      FROM cinema_entry e JOIN cinema_source s ON s.id=e.source_id
                      LEFT JOIN json_each(?) m ON m.key=s.id
                     WHERE NOT EXISTS (SELECT 1 FROM cinema_exclusion x WHERE x.entry_id=e.id)
                    ) WHERE kind IN \(kinds) AND \(predicate)\(ownerFilter)
                ORDER BY added_at DESC,id LIMIT ?
                """, args)
            return try rows.compactMap { row in
                guard let id = row["id"]?.stringValue, let added = row["added_at"]?.doubleValue,
                      let sid = row["sid"], let payload = row["sp"], let online = row["online"] else { throw CinemaError.invalidRecord }
                var owner = try source(["id": sid, "payload": payload, "online": online])
                let record = try decode(row, as: CinemaRecord.self)
                let directory: URL?
                if owner.kind == .removableVolume {
                    // Re-materialize from the actual row under the same volume snapshot. A source
                    // replaced between snapshot and query must not inherit another source's root.
                    guard let resolved = try? resolver.resolve(owner, volumes: volumes),
                          resolved.standardizedFileURL.path == row["mounted_root"]?.stringValue else { return nil }
                    directory = resolved
                    owner.isOnline = true
                } else {
                    directory = folder.isFileURL ? try CinemaPath.localRoot(owner.path) : nil
                }
                return try record.materialize(id: id, addedAt: Date(timeIntervalSince1970: added), source: owner, folder: directory)
            }
        }
    }

    /// A read snapshot spans entries, preferences and only those library rows that
    /// have matching cinema paths. Never initialize, migrate or write library tables.
    func loadCatalog(persistHistory: Bool, readiness: [String: CinemaSourceReading]? = nil,
                     mountedVolumes: [CinemaVolume]? = nil) throws -> CinemaCatalogInput {
        try Task.checkCancellation()
        let volumes: [CinemaVolume]
        if let mountedVolumes { volumes = mountedVolumes }
        else {
            let needsVolumes = try db.withLock { try allSources().contains { $0.kind == .removableVolume } }
            volumes = needsVolumes ? resolver.mountedVolumes() : []
        }
        return try db.withLock {
            try db.execute("SAVEPOINT cinema_read")
            do {
                let result = try read(volumes: volumes, readiness: readiness, persistHistory: persistHistory)
                try db.execute("RELEASE cinema_read")
                return result
            } catch {
                try? db.execute("ROLLBACK TO cinema_read; RELEASE cinema_read")
                throw error
            }
        }
    }

    private func read(volumes: [CinemaVolume], readiness: [String: CinemaSourceReading]?, persistHistory: Bool) throws -> CinemaCatalogInput {
        var result = CinemaCatalogInput()
        var folders: [String: URL] = [:], owners: [String: CinemaSource] = [:]
        for var source in try allSources() {
            if !source.kind.isRemote {
                let url = try? resolver.resolve(source, volumes: volumes)
                folders[source.id] = url
                if source.kind == .removableVolume { source.isOnline = url != nil }
            }
            if let readiness, source.kind.isRemote || source.kind == .mountedShare {
                let reading = readiness[source.id]
                source.isOnline = reading?.stamp.registration == source.registrationID && reading?.state.shownOnline == true
            }
            owners[source.id] = source
            result.sources.append(source)
        }
        let exclusions = try db.query("SELECT entry_id FROM cinema_exclusion LIMIT \(Self.maxRows + 1)")
        guard exclusions.count <= Self.maxRows else { throw CinemaError.scanLimitExceeded }
        result.excludedIDs = Set(exclusions.compactMap { $0["entry_id"]?.stringValue })
        let preferences = try db.prepare("SELECT title_id,payload FROM cinema_title_pref LIMIT \(Self.maxRows + 1)")
        while try preferences.step() {
            let row = preferences.row
            let preference = try decode(row, as: CinemaTitlePreference.self)
            guard preference.titleID == row["title_id"]?.stringValue else { throw CinemaError.invalidRecord }
            result.preferences[preference.titleID] = preference
            guard result.preferences.count <= Self.maxRows else { throw CinemaError.scanLimitExceeded }
        }
        let statement = try db.prepare("""
            SELECT e.id,e.source_id,e.added_at,e.payload FROM cinema_entry e
            WHERE NOT EXISTS(SELECT 1 FROM cinema_exclusion x WHERE x.entry_id=e.id)
            ORDER BY e.added_at DESC,e.id LIMIT \(Self.maxRows + 1)
            """)
        let join = CinemaLibraryJoin(database: db, directories: directories, persistHistory: persistHistory)
        var entries: [CinemaEntry] = [], paths: [[String]] = []
        func flush() throws {
            guard !entries.isEmpty else { return }
            try join.hydrate(&entries, paths: paths)
            result.entries += entries
            entries.removeAll(keepingCapacity: true)
            paths.removeAll(keepingCapacity: true)
        }
        while try statement.step() {
            try Task.checkCancellation()
            guard result.entries.count + entries.count < Self.maxRows else { throw CinemaError.scanLimitExceeded }
            let row = statement.row
            guard let id = row["id"]?.stringValue, let date = row["added_at"]?.doubleValue else { throw CinemaError.invalidRecord }
            let ownerID = row["source_id"]?.stringValue
            let record = try decode(row, as: CinemaRecord.self)
            let entry = try record.materialize(id: id, addedAt: Date(timeIntervalSince1970: date),
                                               source: ownerID.flatMap { owners[$0] }, folder: ownerID.flatMap { folders[$0] })
            entries.append(entry)
            var lookups: [String] = []
            if let url = entry.stableURL { lookups.append(url.isFileURL ? url.path : url.absoluteString) }
            if let ownerID, let owner = owners[ownerID], owner.kind == .removableVolume {
                // A different disk can occupy the old mount point. In that case
                // media.path alone no longer identifies our copy; fail closed.
                for alias in record.aliases.prefix(4) where !lookups.contains(alias) {
                    guard alias.hasPrefix("/"), !alias.utf8.contains(0),
                          alias.hasSuffix("/" + record.relativePath) else { continue }
                    let conflict = volumes.contains { disk in
                        disk.uuid.caseInsensitiveCompare(owner.volumeUUID ?? "") != .orderedSame
                            && alias.hasPrefix(disk.root.path + "/")
                    }
                    if !conflict { lookups.append(alias) }
                }
            }
            paths.append(lookups)
            if entries.count == Self.batchSize { try flush() }
        }
        try flush()
        return result
    }
}


/// Bounded indexed probes against optional v3 tables. No whole-history enumeration,
/// no N+1 per-title requests, and no artwork updates or network side effects.
private struct CinemaLibraryJoin {
    private typealias Row = [String: SQLiteValue]
    private let db: SQLiteDatabase
    private let directories: ArtworkDirectories
    private let persistHistory: Bool
    private let tables: Set<String>

    init(database: SQLiteDatabase, directories: ArtworkDirectories, persistHistory: Bool) {
        self.db = database
        self.directories = directories
        self.persistHistory = persistHistory
        tables = Set(["media", "media_identity", "favorites", "artwork", "film_collection_member"].filter(database.tableExists))
    }

    func hydrate(_ entries: inout [CinemaEntry], paths: [[String]]) throws {
        try Task.checkCancellation()
        let rows = try mediaRows(paths.flatMap { $0 })
        for index in entries.indices {
            guard let match = paths[index].lazy.compactMap({ rows[$0] }).first else { continue }
            entries[index].mediaID = match["id"]?.intValue
            entries[index].favoriteRowID = match["favorite"]?.intValue
            entries[index].isFavorite = entries[index].favoriteRowID != nil
            entries[index].duration = max(0, match["duration"]?.doubleValue ?? 0)
            entries[index].videoHeight = match["height"]?.intValue.map(Int.init)
            entries[index].audioCodec = match["audio_codec"]?.stringValue
            if persistHistory {
                // A metadata probe can insert a blank row at the new mount point.
                // Keep its identity, but recover watch state from an older alias
                // only while the canonical row has no state of its own.
                let history: Row
                if paths[index].count > 1 && !hasHistory(match) {
                    history = paths[index].compactMap { rows[$0] }.filter(hasHistory).max {
                        ($0["last_played"]?.doubleValue ?? 0) < ($1["last_played"]?.doubleValue ?? 0)
                    } ?? match
                } else { history = match }
                if entries[index].duration <= 0 {
                    entries[index].duration = max(0, history["duration"]?.doubleValue ?? 0)
                }
                entries[index].resumePosition = max(0, history["resume_position"]?.doubleValue ?? 0)
                entries[index].lastPlayedAt = history["last_played"]?.doubleValue.map { Date(timeIntervalSince1970: $0) }
                entries[index].watched = history["watched"]?.boolValue == true
                let current = entries[index]
                if current.isResumable {
                    entries[index].watchProgress = current.duration > 0 ? current.resumePosition / current.duration : 0
                } else if current.watched { entries[index].watchProgress = 1 }
            }
        }

        let ids = Set(entries.compactMap(\.mediaID)).map(SQLiteValue.integer)
        if tables.contains("media_identity"), !ids.isEmpty {
            let identities = try keyed("SELECT * FROM media_identity WHERE media_id", key: "media_id", values: ids)
            for i in entries.indices {
                guard let id = entries[i].mediaID, let row = identities[String(id)] else { continue }
                applyIdentity(row, to: &entries[i])
            }
        }

        let files = entries.indices.filter { entries[$0].sourceID != nil }
        let keys = Set(files.compactMap { entries[$0].identityKey }).map(SQLiteValue.text)
        if tables.contains("artwork"), !keys.isEmpty {
            let art = try keyed("SELECT * FROM artwork WHERE title_key", key: "title_key", values: keys)
            for i in files {
                guard let key = entries[i].identityKey, let row = art[key] else { continue }
                applyArtwork(row, to: &entries[i])
            }
        }

        if tables.contains("film_collection_member") {
            let movieIDs = Set(files.compactMap { movieID(entries[$0]) }).map(SQLiteValue.text)
            guard !movieIDs.isEmpty else { return }
            let members = try keyed("""
                SELECT member_id,collection_id,collection_name FROM film_collection_member
                WHERE provider=? AND media=? AND member_id
                """, key: "member_id", values: movieIDs,
                prefix: [.text(ArtworkService.tmdb.rawValue), .text(TMDBMediaType.movie.rawValue)])
            for i in files {
                guard let member = movieID(entries[i]), let row = members[member],
                      let id = CinemaMetadata.text(row["collection_id"]?.stringValue) else { continue }
                entries[i].collectionIDs = [id]
                if let name = CinemaMetadata.text(row["collection_name"]?.stringValue) { entries[i].collectionNames = [name] }
            }
        }
    }

    private func hasHistory(_ row: Row) -> Bool {
        row["watched"]?.boolValue == true || (row["resume_position"]?.doubleValue ?? 0) > 0
            || (row["last_played"]?.doubleValue ?? 0) > 0
    }

    private func mediaRows(_ paths: [String]) throws -> [String: Row] {
        guard tables.contains("media"), !paths.isEmpty else { return [:] }
        let paths = Array(Set(paths))
        var result: [String: Row] = [:]
        let watch = persistHistory ? ",m.resume_position,m.last_played,m.watched" : ""
        let favorite = tables.contains("favorites")
            ? "(SELECT f.id FROM favorites f WHERE f.media_id=m.id)" : "NULL"
        let fields = "m.id,m.duration,m.height,m.audio_codec,\(favorite) AS favorite\(watch)"
        for start in stride(from: 0, to: paths.count, by: 200) {
            try Task.checkCancellation()
            let batch = paths[start..<min(paths.count, start + 200)]
            let sql: String
            if let aliases = CloudDriveAddress.batchAliases(for: batch, table: .media) {
                // The shared alias rule normally ranks renamed paths by last_played.
                // Mask that column at the source when history is off, retaining only
                // the account/item identity and deterministic rowid tie break.
                let mask = persistHistory ? "" : ",media AS NOT MATERIALIZED (SELECT rowid AS rowid,path,NULL AS last_played FROM main.media)"
                sql = """
                    \(aliases.cte)\(mask) SELECT r.lookup AS path,\(fields) FROM requested r
                    JOIN main.media m ON m.path=\(aliases.selectedPath)
                    """
            } else {
                let marks = Array(repeating: "?", count: batch.count).joined(separator: ",")
                sql = "SELECT m.path,\(fields) FROM media m WHERE m.path IN (\(marks))"
            }
            for row in try db.query(sql, batch.map(SQLiteValue.text)) {
                if let key = row["path"]?.stringValue { result[key] = row }
            }
        }
        return result
    }

    private func keyed(_ sql: String, key: String, values: [SQLiteValue], prefix: [SQLiteValue] = []) throws -> [String: Row] {
        try Task.checkCancellation()
        let marks = Array(repeating: "?", count: values.count).joined(separator: ",")
        var result: [String: Row] = [:]
        for row in try db.query("\(sql) IN (\(marks))", prefix + values) {
            if let id = row[key]?.stringValue { result[id] = row }
        }
        return result
    }

    private func applyIdentity(_ row: Row, to entry: inout CinemaEntry) {
        entry.usedNFOIdentity = row["source"]?.stringValue == "nfo"
        if let title = CinemaMetadata.text(row["title"]?.stringValue) { entry.title = title }
        if let identity = CinemaMetadata.text(row["series_key"]?.stringValue) { entry.identityKey = identity }
        if let year = row["year"]?.intValue { entry.year = Int(year) }
        if let season = row["season"]?.intValue { entry.season = Int(season) }
        if let episode = row["episode"]?.intValue { entry.episode = Int(episode) }
        switch row["guess"]?.stringValue {
        case "film": entry.isFilm = true
        case "series": entry.isFilm = false
        case "anime":
            entry.category = .anime
            entry.isFilm = row["kind"]?.stringValue == "movie"
        default: break
        }
        var ids: [String: String] = [:]
        for pair in (row["provider_ids"]?.stringValue ?? "").split(separator: ",") {
            let parts = pair.split(separator: ":", maxSplits: 1)
            if parts.count == 2 { ids[String(parts[0])] = String(parts[1]) }
        }
        if let id = CinemaMetadata.providerID(ids, isFilm: entry.isFilm) { entry.providerID = id }
    }

    private func applyArtwork(_ row: Row, to entry: inout CinemaEntry) {
        guard (row["rescoped_to"]?.stringValue ?? "").isEmpty else { return }
        if let raw = row["source"]?.stringValue, let source = ArtworkSource(rawValue: raw) {
            entry.storedPosterFacts = PosterLookupFacts(
                source: source, provider: row["provider"]?.stringValue ?? "",
                usedNFO: entry.usedNFOIdentity == true, stamp: row["source_stamp"]?.stringValue ?? "",
                fetchedAt: row["fetched_at"]?.doubleValue.flatMap {
                    $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil
                }, userLocked: row["user_locked"]?.boolValue == true)
        }
        guard row["source"]?.stringValue != "miss" else { return }
        if let title = CinemaMetadata.text(row["matched_title"]?.stringValue) { entry.title = title }
        if let year = row["matched_year"]?.intValue, year > 0 { entry.year = Int(year) }
        switch row["content_media"]?.stringValue {
        case "movie": entry.isFilm = true
        case "tv": entry.isFilm = false
        default: break
        }
        if let genres = row["content_genres"]?.stringValue {
            let facts = genres.split { !$0.isNumber }.prefix(32).compactMap { Int($0) }
            if !facts.isEmpty { entry.genres = facts.map { CinemaGenre(String($0)) } }
        }
        if let provider = row["provider"]?.stringValue?.lowercased(),
           let rawID = row["provider_id"]?.stringValue,
           let id = CinemaMetadata.providerID([provider: rawID], isFilm: entry.isFilm) { entry.providerID = id }
        if let expires = row["expires_at"]?.doubleValue, expires <= Date().timeIntervalSince1970 { return }
        guard let name = row["file"]?.stringValue, !name.contains("/"), CinemaPath.relative(name) else { return }
        let folder = row["source"]?.stringValue == "user" ? directories.userImages : directories.cache
        entry.posterURL = folder.appendingPathComponent(name, isDirectory: false)
    }

    private func movieID(_ entry: CinemaEntry) -> String? {
        guard let id = entry.providerID, id.hasPrefix("tmdb:movie:") else { return nil }
        return String(id.dropFirst("tmdb:movie:".count))
    }
}
