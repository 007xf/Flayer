import Foundation

/// Independently selectable capabilities; the owner injects a dynamic check which also requires the VOD master.
public enum VodPlayerFeature: String, CaseIterable, Codable, Sendable {
    case hlsEdits, skipPoints, midrollSkips, skipPointTransfer, autoNextEpisode, seriesRate, anime4K
}

public enum VodPlayerError: String, Error, Equatable, Sendable {
    case disabled, invalidTitle, invalidMarkers, invalidRate, invalidDocument, unsupportedVersion
    case limitExceeded, storageUnavailable, invalidRule, notVodPlayback
    case effectsUnavailable, incompatiblePictureMode
}

public struct VodMarkerInterval: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public init(start: Double, end: Double) { self.start = start; self.end = end }
}

/// Seconds on a title's playback timeline, not persisted transport URLs. All episodes sharing titleKey share the record.
public struct VodSkipPoints: Codable, Equatable, Sendable {
    public var introEnd: Double?
    public var outroStart: Double?
    public var middle: [VodMarkerInterval]
    public init(introEnd: Double? = nil, outroStart: Double? = nil, middle: [VodMarkerInterval] = []) {
        self.introEnd = introEnd; self.outroStart = outroStart; self.middle = middle
    }
    fileprivate func validated() throws -> Self {
        let limit = 7 * 24 * 3600.0
        func time(_ s: Double) -> Bool { s.isFinite && s >= 0 && s <= limit }
        guard middle.count <= 64 else { throw VodPlayerError.limitExceeded }
        guard introEnd.map({ time($0) && $0 > 0 }) ?? true,
              outroStart.map({ time($0) && $0 > 0 }) ?? true,
              (introEnd ?? 0) < (outroStart ?? limit + 1) else { throw VodPlayerError.invalidMarkers }
        let sorted = middle.sorted { $0.start < $1.start }
        var last = introEnd ?? 0
        for point in sorted {
            guard time(point.start), time(point.end), point.start >= last, point.end > point.start,
                  point.end <= (outroStart ?? limit) else { throw VodPlayerError.invalidMarkers }
            last = point.end
        }
        return .init(introEnd: introEnd, outroStart: outroStart, middle: sorted)
    }
}

@MainActor public final class VodPlaybackProfiles {
    public typealias Gate = @MainActor (VodPlayerFeature) -> Bool
    private struct Entry: Codable { let titleKey: String; let markers: VodSkipPoints }
    private struct Document: Codable { let version: Int; let entries: [Entry] }
    private let url: URL?
    /// The selected storage mode, not a health check on the backing file.
    public var isPersistent: Bool { url != nil }
    private let gate: Gate
    private var database: SQLiteDatabase?
    /// Invalidates the player's single active-marker cache, not a per-frame database poll.
    private(set) var revision: UInt64 = 0
    var onMarkersSet: (@MainActor (String, VodSkipPoints) -> Void)?
    public init(databaseURL: URL?, enabled: @escaping Gate = { _ in false }) { self.url = databaseURL; self.gate = enabled }
    private func require(_ features: VodPlayerFeature...) throws {
        guard features.allSatisfy({ gate($0) }) else { throw VodPlayerError.disabled }
    }
    private func validKey(_ s: String) -> Bool {
        VodURLCodec.encode(.init(titleKey: s, episodeNumber: 1, displayName: "media")) != nil
    }
    private func check(_ key: String) throws { guard validKey(key) else { throw VodPlayerError.invalidTitle } }
    private func db<T>(_ body: (SQLiteDatabase) throws -> T) throws -> T {
        do {
            if database == nil {
                let candidate = try SQLiteDatabase(path: url?.path ?? ":memory:")
                try candidate.execute("""
                CREATE TABLE IF NOT EXISTS vod_playback_profile (
                    title_key TEXT PRIMARY KEY, markers BLOB, rate REAL
                );
                """)
                database = candidate
            }
            guard let database else { throw VodPlayerError.storageUnavailable }
            return try body(database)
        } catch let e as VodPlayerError { throw e }
        catch { throw VodPlayerError.storageUnavailable }
    }
    func storedHLSRules() throws -> [VodHLSRules] {
        try require(.hlsEdits)
        return try db { d in
            guard d.tableExists("vod_hls_editor_config"),
                  let data = try d.query("SELECT body FROM vod_hls_editor_config WHERE id=1").first?["body"]?.dataValue else { return [] }
            guard data.count <= 2_000_000, let records = try? JSONDecoder().decode([VodHLSRules.Stored].self, from: data), records.count <= 64 else {
                throw VodPlayerError.invalidDocument
            }
            let decoded = try records.map(VodHLSRules.init(stored:))
            guard !decoded.indices.contains(where: { i in decoded[..<i].contains { $0.admits(decoded[i].origin) } }) else {
                throw VodPlayerError.invalidDocument
            }
            return decoded
        }
    }
    func storeHLSRules(_ rules: [VodHLSRules]) throws {
        try require(.hlsEdits)
        try db { d in try d.transaction {
            let data = try JSONEncoder().encode(rules.map(\.stored))
            guard data.count <= 2_000_000 else { throw VodPlayerError.limitExceeded }
            try d.execute("CREATE TABLE IF NOT EXISTS vod_hls_editor_config(id INTEGER PRIMARY KEY CHECK(id=1), body BLOB NOT NULL)")
            try d.run("INSERT INTO vod_hls_editor_config(id,body) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body", [.blob(data)])
        } }
    }
    func storedHLSAutomaticThresholds() throws -> VodHLSAutomaticThresholds {
        try require(.hlsEdits)
        return try db { d in
            guard d.tableExists("vod_hls_automatic"),
                  let row = try d.query("SELECT max_seconds,max_fraction FROM vod_hls_automatic WHERE id=1").first
            else { return try .init() }
            guard let seconds = row["max_seconds"]?.doubleValue, let fraction = row["max_fraction"]?.doubleValue,
                  let limits = try? VodHLSAutomaticThresholds(maximumGroupSeconds: seconds, maximumRemovedFraction: fraction)
            else { throw VodPlayerError.invalidDocument }
            return limits
        }
    }
    func storeHLSAutomaticThresholds(_ value: VodHLSAutomaticThresholds) throws {
        try require(.hlsEdits)
        try db { d in try d.transaction {
            try d.execute("""
                CREATE TABLE IF NOT EXISTS vod_hls_automatic(
                    id INTEGER PRIMARY KEY CHECK(id=1),
                    max_seconds REAL NOT NULL DEFAULT 30,
                    max_fraction REAL NOT NULL DEFAULT 0.05
                )
                """)
            try d.run("""
                INSERT INTO vod_hls_automatic(id,max_seconds,max_fraction) VALUES(1,?,?)
                ON CONFLICT(id) DO UPDATE SET max_seconds=excluded.max_seconds,max_fraction=excluded.max_fraction
                """, [.real(value.maximumGroupSeconds), .real(value.maximumRemovedFraction)])
        } }
    }
    private func decodeMarkers(_ bytes: Data) throws -> VodSkipPoints {
        guard bytes.count <= 32 * 1024,
              let s = try? JSONDecoder().decode(VodSkipPoints.self, from: bytes),
              let validated = try? s.validated() else { throw VodPlayerError.invalidDocument }
        return validated
    }
    public func markers(for titleKey: String) throws -> VodSkipPoints {
        try require(.skipPoints); try check(titleKey)
        let bytes = try db { try $0.query("SELECT markers FROM vod_playback_profile WHERE title_key=?", [.text(titleKey)]).first?["markers"]?.dataValue }
        var markers = try bytes.map(decodeMarkers) ?? .init()
        if !gate(.midrollSkips) { markers.middle = [] }
        return markers
    }
    private func existingMarkers(_ database: SQLiteDatabase, _ key: String) throws -> VodSkipPoints {
        let bytes = try database.query("SELECT markers FROM vod_playback_profile WHERE title_key=?", [.text(key)]).first?["markers"]?.dataValue
        return try bytes.map(decodeMarkers) ?? .init()
    }
    private func save(_ markers: VodSkipPoints, key: String, db: SQLiteDatabase) throws {
        let bytes = try JSONEncoder().encode(markers)
        try db.run("INSERT INTO vod_playback_profile(title_key,markers) VALUES(?,?) ON CONFLICT(title_key) DO UPDATE SET markers=excluded.markers",
                   [.text(key), .blob(bytes)])
    }
    public func setMarkers(_ points: VodSkipPoints, for titleKey: String) throws {
        try require(.skipPoints); try check(titleKey)
        if !points.middle.isEmpty { try require(.midrollSkips) }
        try db { d in try d.transaction {
            var m = points
            if !gate(.midrollSkips) { m.middle = try existingMarkers(d, titleKey).middle }
            try save(try m.validated(), key: titleKey, db: d)
        } }
        revision &+= 1
        onMarkersSet?(titleKey, points)
    }
    /// When midroll is switched off, clearing removes only intro/outro; dormant segments are preserved.
    public func clearMarkers(for titleKey: String) throws {
        try require(.skipPoints); try check(titleKey)
        try db { d in try d.transaction {
            let keep = !gate(.midrollSkips) ? try existingMarkers(d, titleKey).middle : []
            if keep.isEmpty {
                try d.run("UPDATE vod_playback_profile SET markers=NULL WHERE title_key=?", [.text(titleKey)])
                try d.run("DELETE FROM vod_playback_profile WHERE title_key=? AND rate IS NULL AND markers IS NULL", [.text(titleKey)])
            } else { try save(.init(middle: keep), key: titleKey, db: d) }
        } }
        revision &+= 1
    }
    public func rate(for titleKey: String) throws -> Double? {
        try require(.seriesRate); try check(titleKey)
        let stored = try db { try $0.query("SELECT rate FROM vod_playback_profile WHERE title_key=?", [.text(titleKey)]).first?["rate"]?.doubleValue }
        guard stored.map({ $0.isFinite && (0.0625...16).contains($0) }) ?? true else { throw VodPlayerError.invalidDocument }
        return stored
    }
    public func setRate(_ rate: Double?, for titleKey: String) throws {
        try require(.seriesRate); try check(titleKey)
        guard rate.map({ $0.isFinite && (0.0625...16).contains($0) }) ?? true else { throw VodPlayerError.invalidRate }
        try db { d in try d.transaction {
            if let rate {
                try d.run("INSERT INTO vod_playback_profile(title_key,rate) VALUES(?,?) ON CONFLICT(title_key) DO UPDATE SET rate=excluded.rate",
                          [.text(titleKey), .real(rate)])
            } else {
                try d.run("UPDATE vod_playback_profile SET rate=NULL WHERE title_key=?", [.text(titleKey)])
                try d.run("DELETE FROM vod_playback_profile WHERE title_key=? AND rate IS NULL AND markers IS NULL", [.text(titleKey)])
            }
        } }
    }
    public func exportSkipPoints() throws -> Data {
        try require(.skipPoints, .skipPointTransfer)
        let entries: [Entry] = try db { d in
            // Limit before retrieving BLOBs, rather than materializing the whole table on an oversized export.
            guard (try d.scalarInt("SELECT count(*) FROM vod_playback_profile WHERE markers IS NOT NULL") ?? 0) <= 1024 else { throw VodPlayerError.limitExceeded }
            let stmt = try d.prepare("SELECT title_key,markers FROM vod_playback_profile WHERE markers IS NOT NULL ORDER BY title_key")
            var out: [Entry] = [], size = 0
            while try stmt.step() {
                guard let key = stmt.value(at: 0).stringValue, validKey(key), let bytes = stmt.value(at: 1).dataValue else { throw VodPlayerError.invalidDocument }
                size += bytes.count; guard size <= 1_048_576 else { throw VodPlayerError.limitExceeded }
                var value = try decodeMarkers(bytes); if !gate(.midrollSkips) { value.middle = [] }
                out.append(.init(titleKey: key, markers: value))
            }
            return out
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Document(version: 1, entries: entries))
        guard data.count <= 1_048_576 else { throw VodPlayerError.limitExceeded }
        return data
    }
    /// Atomic merge by title. Other titles and every playback rate are left alone.
    @discardableResult public func importSkipPoints(_ data: Data) throws -> Int {
        let report = try importSkipPointsReporting(data)
        // The original API counted accepted entries, including identical ones.
        return report.imported + report.replaced + report.skipped.count
    }

    public func importSkipPointsReporting(_ data: Data) throws -> VodSkipImportResult {
        try require(.skipPoints, .skipPointTransfer)
        guard data.count <= 1_048_576 else { throw VodPlayerError.limitExceeded }
        guard let doc = try? JSONDecoder().decode(Document.self, from: data) else { throw VodPlayerError.invalidDocument }
        guard doc.version == 1 else { throw VodPlayerError.unsupportedVersion }
        guard doc.entries.count <= 1024 else { throw VodPlayerError.limitExceeded }
        var keys = Set<String>()
        for e in doc.entries {
            try check(e.titleKey); guard keys.insert(e.titleKey).inserted else { throw VodPlayerError.invalidDocument }
            if !e.markers.middle.isEmpty { try require(.midrollSkips) }; _ = try e.markers.validated()
        }
        var imported = 0, replaced = 0
        var skipped: [VodSkipImportSkip] = []
        try db { d in try d.transaction {
            for (index, e) in doc.entries.enumerated() {
                let bytes = try d.query("SELECT markers FROM vod_playback_profile WHERE title_key=?",
                                        [.text(e.titleKey)]).first?["markers"]?.dataValue
                var points = e.markers
                if let bytes {
                    // A dormant midroll must survive the merge. A corrupt record may only be
                    // overwritten if the old API would have permitted a full replacement.
                    let prior = try? decodeMarkers(bytes)
                    if !gate(.midrollSkips) {
                        guard let prior else { throw VodPlayerError.invalidDocument }
                        points.middle = prior.middle
                    }
                    points = try points.validated()
                    if prior == points {
                        skipped.append(.init(index: index, reason: .unchanged))
                        continue
                    }
                    replaced += 1
                } else {
                    // A rate-only row is not an existing marker record.
                    points = try points.validated()
                    imported += 1
                }
                try save(points, key: e.titleKey, db: d)
            }
        } }
        if imported + replaced > 0 { revision &+= 1 }
        return .init(imported: imported, replaced: replaced, skipped: skipped)
    }
}

public struct VodSkipImportResult: Equatable, Sendable {
    public let imported: Int
    public let replaced: Int
    public let skipped: [VodSkipImportSkip]
}

public struct VodSkipImportSkip: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case unchanged }
    /// Zero-based position in the supplied document, never a title key or media URL.
    public let index: Int
    public let reason: Reason
}
