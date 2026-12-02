import Foundation
import CryptoKit

/// Where poster files live. Fetched and generated posters are cache and can always be rebuilt; images the
/// user chose are kept in Application Support until the user reverts them.
public struct ArtworkDirectories: Equatable, Sendable {
    public var cache: URL
    public var userImages: URL
    var titleDetails: URL {
        cache.deletingLastPathComponent().appendingPathComponent(cache.lastPathComponent + "-TitleDetails", isDirectory: true)
    }
    var driveFrames: URL {
        cache.appendingPathComponent(DriveFrameCache.folderName, isDirectory: true)
    }

    public init(cache: URL, userImages: URL) {
        self.cache = cache
        self.userImages = userImages
    }

    /// `~/Library/Caches/Flayer/Artwork` and `~/Library/Application Support/Flayer/Artwork`, resolved the same
    /// way the library resolves its own folder (so a scratch home keeps test runs inside the scratch home).
    public static func standard(fileManager: FileManager = .default) -> ArtworkDirectories {
        let caches = FlayerStorageLocations.caches(using: fileManager)
        let support = FlayerStorageLocations.applicationSupport(using: fileManager)
        return ArtworkDirectories(cache: caches.appendingPathComponent("Artwork", isDirectory: true),
                                  userImages: support.appendingPathComponent("Artwork", isDirectory: true))
    }

    /// For a library database that is not in the standard place: folders next to it.
    public static func beside(databaseURL: URL) -> ArtworkDirectories {
        let folder = databaseURL.deletingLastPathComponent()
        return ArtworkDirectories(cache: folder.appendingPathComponent("Artwork-cache", isDirectory: true),
                                  userImages: folder.appendingPathComponent("Artwork-user", isDirectory: true))
    }
}

public enum ArtworkSource: String, Sendable, Equatable {
    /// An image the user chose.
    case user
    /// A picture beside the video.
    case sidecar
    /// A cover inside the media file.
    case embedded
    /// Fetched from an online service.
    case online
    /// Drawn by Flayer.
    case generated
    /// A remembered failure to find artwork (not retried before it expires).
    case miss
}

public enum IdentitySource: String, Sendable, Equatable {
    case name, nfo
}

/// What was identified for one media row.
public struct MediaIdentityRecord: Equatable, Sendable {
    public var mediaID: Int64
    public var title: String
    public var alternateTitle: String
    public var year: Int?
    public var season: Int?
    public var seasonEnd: Int?
    public var episode: Int?
    public var episodeEnd: Int?
    public var kind: MediaTitleKind
    public var guess: MediaKindGuess
    public var seriesKey: String
    public var providerIDs: [String: String]
    public var source: IdentitySource
    public var identifiedAt: Date
    /// Size and modification date of the media file at the time, to notice a replaced file.
    public var fileSize: Int64
    public var fileModified: Date?

    public init(mediaID: Int64, parsed: ParsedMediaTitle, source: IdentitySource = .name, identifiedAt: Date = Date(),
                fileSize: Int64 = 0, fileModified: Date? = nil) {
        self.mediaID = mediaID
        self.title = parsed.title
        self.alternateTitle = parsed.alternateTitle ?? ""
        self.year = parsed.year
        self.season = parsed.season
        self.seasonEnd = parsed.seasonEnd
        self.episode = parsed.episode
        self.episodeEnd = parsed.episodeEnd
        self.kind = parsed.kind
        self.guess = parsed.kindGuess
        self.seriesKey = parsed.titleKey
        self.providerIDs = parsed.providerIDs
        self.source = source
        self.identifiedAt = identifiedAt
        self.fileSize = fileSize
        self.fileModified = fileModified
    }
}

/// The artwork decision for one title key.
public struct ArtworkRecord: Equatable, Sendable {
    public var titleKey: String
    public var source: ArtworkSource
    public var provider: String
    public var providerID: String
    /// File name inside the cache folder (or the user folder for `.user`); empty for a miss.
    public var fileName: String
    public var fileSize: Int64
    public var width: Int
    public var height: Int
    /// Size and date of the side-car file this was made from, to notice a changed file.
    public var sourceStamp: String
    public var fetchedAt: Date
    public var expiresAt: Date?
    public var attempts: Int
    /// The user chose this (an image, or a match): automatic work must not replace it.
    public var userLocked: Bool
    public var lastUsedAt: Date
    /// TMDB movie / tv flag and genre ids of the matched row, kept for the audio effects; nil when unknown or not from TMDB.
    public var contentFacts: PosterContentFacts? = nil
    /// Localized title as returned by the matched online provider (e.g. TMDB); nil when not from an online match.
    public var matchedTitle: String? = nil
    /// Release or first-air year as returned by the matched online provider; nil when unknown.
    public var matchedYear: Int? = nil

    public func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

/// Manual placement role chosen by the user for a single media file path (`media_placement.role`).
public enum MediaPlacementRole: String, Sendable, Equatable, Codable {
    case episode
    case special
    case film
    case standalone
}

/// One per-file manual placement / match override row in `media_placement`.
public struct MediaPlacementRecord: Equatable, Sendable {
    public var path: String
    public var role: MediaPlacementRole
    /// Series key that owns this file when placed into a series (e.g. via "加入剧集…" or row menu), or nil for `.standalone`.
    public var seriesKey: String?
    /// Hand-chosen TMDB reference: a TMDB movie id for a film, or a season-0 episode number for a special.
    public var tmdbRef: String?
    public var updatedAt: Date

    public init(path: String, role: MediaPlacementRole, seriesKey: String? = nil, tmdbRef: String? = nil, updatedAt: Date = Date()) {
        self.path = path
        self.role = role
        self.seriesKey = seriesKey
        self.tmdbRef = tmdbRef
        self.updatedAt = updatedAt
    }
}

public enum ArtworkLookup: Equatable, Sendable {
    /// Nothing known (or the file is gone).
    case missing
    /// A usable picture.
    case ready(ArtworkRecord, URL)
    /// A record whose expiry date has passed: re-fetch, do not show.
    case expired(ArtworkRecord)
    /// A remembered failure that has not expired: do not ask again yet.
    case knownMiss(ArtworkRecord)
}

public enum ArtworkStoreError: Error, Equatable, Sendable {
    case notMigrated
    case locked
    case unsupported
    case fileWriteFailed
    /// The history was cleared after the work that wanted to write this began.
    case cleared
    /// Play history recording is turned off, so manual placement writes are refused.
    case historyOff
}

public enum ArtworkExpiry {
    public static let day: TimeInterval = 86_400
    /// TMDB data and images may be kept for six months at most.
    public static let tmdb: TimeInterval = 180 * day
    /// A title with no artwork found is not looked up again for 30 days unless the user asks.
    public static let miss: TimeInterval = 30 * day
}

/// SQLite records plus poster files. Safe to call from any thread: it owns a second connection to the library
/// database (WAL mode lets it work while the library, on the main actor, reads and writes) and serialises its
/// own compound operations.
public final class ArtworkStore: @unchecked Sendable {
    public static let defaultCacheLimit = 160 * 1024 * 1024

    public let directories: ArtworkDirectories
    public let cacheLimit: Int
    private let database: SQLiteDatabase
    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private let fileManager = FileManager.default
    private let detailPolicy: TitleDetailCachePolicy
    private let detailFiles: TitleDetailCacheFiles
    /// Counts clears of automatic data (clear history, clear cache). Work that began before a clear must not write after it.
    /// Shared by every store object on the same database file, because the library and the resolver each own one.
    private let clears: ClearCounter
    private var frameWorkEpoch = 0
    private var frameWorkEnabled = true
    private var playingSource: URL?
    private var remoteSamples: [URL: (UUID, Task<PosterFrameOutcome, Never>)] = [:]
    private var hasContentColumns = false
    private var hasMatchedTitleColumns = false
    private var hasPlacementTable = false

    public convenience init(databaseURL: URL, directories: ArtworkDirectories, cacheLimit: Int = ArtworkStore.defaultCacheLimit,
                clock: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(databaseURL: databaseURL, directories: directories, cacheLimit: cacheLimit, clock: clock,
                      detailPolicy: .standard, detailFiles: .live)
    }

    init(databaseURL: URL, directories: ArtworkDirectories, cacheLimit: Int = ArtworkStore.defaultCacheLimit,
         clock: @escaping @Sendable () -> Date = { Date() }, detailPolicy: TitleDetailCachePolicy,
         detailFiles: TitleDetailCacheFiles) throws {
        self.detailPolicy = detailPolicy
        self.detailFiles = detailFiles
        self.directories = directories
        self.cacheLimit = max(1, cacheLimit)
        self.clock = clock
        self.database = try SQLiteDatabase(path: databaseURL.path)
        self.clears = ClearCounter.shared(forPath: databaseURL.standardizedFileURL.path)
        guard database.tableExists("media_identity"), database.tableExists("artwork") else { throw ArtworkStoreError.notMigrated }
        ensureContentColumns()
        ensureMatchedTitleColumns()
        ensurePlacementTable()
        removeRetiredFolders(for: directories.cache)
        removeRetiredFolders(for: directories.titleDetails)
        detailCache.prune(generation: clears.value)
    }

    public func close() { database.close() }

    /// Two nullable columns on `artwork` for the content facts. Added in place when missing, without a version change: an
    /// existing library keeps every row as it is (the columns read as NULL), and an older build ignores the columns. When the
    /// columns cannot be added the store keeps working without them.
    private func ensureContentColumns() {
        func present() -> Bool { database.columnExists("content_media", in: "artwork") && database.columnExists("content_genres", in: "artwork") }
        if !present() {
            if !database.columnExists("content_media", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN content_media TEXT;") }
            if !database.columnExists("content_genres", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN content_genres TEXT;") }
        }
        hasContentColumns = present()
    }

    /// Two nullable columns on `artwork` for the matched online title and year. Additive and without a schema version bump.
    private func ensureMatchedTitleColumns() {
        func present() -> Bool { database.columnExists("matched_title", in: "artwork") && database.columnExists("matched_year", in: "artwork") }
        if !present() {
            if !database.columnExists("matched_title", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN matched_title TEXT;") }
            if !database.columnExists("matched_year", in: "artwork") { _ = try? database.execute("ALTER TABLE artwork ADD COLUMN matched_year INTEGER;") }
        }
        hasMatchedTitleColumns = present()
    }

    /// Additive `media_placement` table for per-file manual placement overrides and hand-chosen TMDB refs.
    private func ensurePlacementTable() {
        if !database.tableExists("media_placement") {
            _ = try? database.execute(MediaLibrary.mediaPlacementSchema)
        }
        hasPlacementTable = database.tableExists("media_placement")
    }

    /// Changes whenever automatic data is cleared. A caller reads it before it starts working and hands it back
    /// to `store` / `saveIdentity`, which refuse to write when a clear happened in between.
    public var currentGeneration: Int { clears.value }

    var frameWorkToken: Int? {
        lock.withLock { frameWorkEnabled ? frameWorkEpoch : nil }
    }

    func setFrameWorkEnabled(_ enabled: Bool) {
        lock.withLock {
            guard frameWorkEnabled != enabled else { return }
            frameWorkEnabled = enabled
            frameWorkEpoch &+= 1
            if !enabled { cancelRemoteSamplesLocked() }
        }
    }

    func setArtworkPlaybackSource(_ url: URL?) {
        lock.withLock {
            playingSource = url
            if let url { remoteSamples[url]?.1.cancel() }
        }
    }

    func sampleRemote(_ url: URL, generation: Int, frameToken: Int,
                      operation: @escaping @Sendable () async -> PosterFrameOutcome) async -> PosterFrameOutcome {
        let sample: (UUID, Task<PosterFrameOutcome, Never>)? = lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value,
                  playingSource != url else { return nil }
            if let running = remoteSamples[url] { return running }
            let task = Task { await operation() }
            let entry = (UUID(), task)
            remoteSamples[url] = entry
            return entry
        }
        guard let (id, task) = sample else {
            return .none(reason: "remote sampling deferred during playback", candidates: [])
        }
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return lock.withLock {
            if remoteSamples[url]?.0 == id { remoteSamples[url] = nil }
            if task.isCancelled {
                return .none(reason: "remote sampling deferred during playback", candidates: [])
            }
            return outcome
        }
    }

    private func cancelRemoteSamplesLocked() {
        for (_, task) in remoteSamples.values { task.cancel() }
        remoteSamples.removeAll()
    }

    // MARK: Playback frames

    static let playbackFrameLimit = 24
    private static let playbackFrameEdge = 480
    private var playbackFramesDirectory: URL {
        directories.cache.appendingPathComponent("PlaybackFrames", isDirectory: true)
    }

    private func playbackFrameURL(for url: URL) -> URL {
        let version = url.isFileURL ? PosterFrameSampler.fileStamp(of: url) : ""
        let identity = url.isFileURL ? url.standardizedFileURL.absoluteString : url.absoluteString
        let digest = SHA256.hash(data: Data((identity + "\u{1}" + version).utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined() + ".ppm"
        return playbackFramesDirectory.appendingPathComponent(name)
    }

    func savePlaybackFrame(_ frame: RGBFrame, for url: URL, generation: Int, frameToken: Int) -> Bool {
        guard max(frame.width, frame.height) <= Self.playbackFrameEdge else { return false }
        let target = playbackFrameURL(for: url)
        var data = Data("P6\n\(frame.width) \(frame.height)\n255\n".utf8)
        data.append(contentsOf: frame.pixels)
        return lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value else { return false }
            do {
                try fileManager.createDirectory(at: playbackFramesDirectory, withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                let others = try fileManager.contentsOfDirectory(at: playbackFramesDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
                    .filter { $0 != target }
                    .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                    .sorted { $0.1 > $1.1 }
                for (old, _) in others.dropFirst(Self.playbackFrameLimit - 1) { try? fileManager.removeItem(at: old) }
                return true
            } catch { return false }
        }
    }

    func playbackFrame(for url: URL, generation: Int, frameToken: Int) -> RGBFrame? {
        let target = playbackFrameURL(for: url)
        return lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value,
                  let data = try? Data(contentsOf: target) else { return nil }
            return RGBFrame.parsePPM(data, maximumPixels: Self.playbackFrameEdge * Self.playbackFrameEdge)?.frame
        }
    }

    func hasPlaybackFrame(for url: URL) -> Bool {
        let target = playbackFrameURL(for: url)
        return lock.withLock { frameWorkEnabled && fileManager.fileExists(atPath: target.path) }
    }

    var detailCache: TitleDetailCache {
        TitleDetailCache(directory: directories.titleDetails, clears: clears, policy: detailPolicy, files: detailFiles, clock: clock)
    }

    // MARK: Identity rows

    public func saveIdentity(_ record: MediaIdentityRecord, ifGeneration expected: Int? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        try database.run("""
            INSERT INTO media_identity (media_id, title, alt_title, year, season, season_end, episode, episode_end, kind, guess,
                                        series_key, provider_ids, source, identified_at, file_size, file_modified)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(media_id) DO UPDATE SET title=excluded.title, alt_title=excluded.alt_title, year=excluded.year,
                season=excluded.season, season_end=excluded.season_end, episode=excluded.episode, episode_end=excluded.episode_end,
                kind=excluded.kind, guess=excluded.guess, series_key=excluded.series_key, provider_ids=excluded.provider_ids,
                source=excluded.source, identified_at=excluded.identified_at, file_size=excluded.file_size, file_modified=excluded.file_modified
            """, [.integer(record.mediaID), .text(record.title), .text(record.alternateTitle), Self.optional(record.year),
                  Self.optional(record.season), Self.optional(record.seasonEnd), Self.optional(record.episode), Self.optional(record.episodeEnd),
                  .text(record.kind.rawValue), .text(record.guess.rawValue), .text(record.seriesKey),
                  .text(Self.encode(ids: record.providerIDs)), .text(record.source.rawValue), .real(record.identifiedAt.timeIntervalSince1970),
                  .integer(record.fileSize), .real(record.fileModified?.timeIntervalSince1970 ?? 0)])
    }

    public func identity(mediaID: Int64) -> MediaIdentityRecord? {
        identities(mediaIDs: [mediaID])[mediaID]
    }

    /// One query per 500 ids, for building the whole wall at once.
    public func identities(mediaIDs: [Int64]) -> [Int64: MediaIdentityRecord] {
        lock.lock(); defer { lock.unlock() }
        var result: [Int64: MediaIdentityRecord] = [:]
        var remaining = mediaIDs[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT * FROM media_identity WHERE media_id IN (\(marks))", chunk.map { .integer($0) }) else { continue }
            for row in rows { if let record = Self.identity(from: row) { result[record.mediaID] = record } }
        }
        return result
    }

    public func removeIdentity(mediaID: Int64) throws {
        lock.lock(); defer { lock.unlock() }
        try database.run("DELETE FROM media_identity WHERE media_id = ?", [.integer(mediaID)])
    }

    public var identityCount: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM media_identity")) ?? 0)
    }

    // MARK: Artwork records

    public func record(forKey key: String) -> ArtworkRecord? {
        records(forKeys: [key])[key]
    }

    public func records(forKeys keys: [String]) -> [String: ArtworkRecord] {
        lock.lock(); defer { lock.unlock() }
        return recordsLocked(keys)
    }

    private func recordsLocked(_ keys: [String]) -> [String: ArtworkRecord] {
        var result: [String: ArtworkRecord] = [:]
        var remaining = keys[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT * FROM artwork WHERE title_key IN (\(marks))", chunk.map { .text($0) }) else { continue }
            for row in rows { if let record = Self.record(from: row) { result[record.titleKey] = record } }
        }
        return result
    }

    /// The TMDB facts stored with the poster match of a title key, if there are any.
    public func contentFacts(forKey key: String) -> PosterContentFacts? { record(forKey: key)?.contentFacts }

    /// The facts of the title a library item was identified as (`media_identity.series_key`, then the artwork record of that key).
    public func contentFacts(forMediaID mediaID: Int64) -> PosterContentFacts? {
        guard let identity = identity(mediaID: mediaID), !identity.seriesKey.isEmpty else { return nil }
        return contentFacts(forKey: identity.seriesKey)
    }

    public var recordCount: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM artwork")) ?? 0)
    }

    public func fileURL(for record: ArtworkRecord) -> URL? {
        guard !record.fileName.isEmpty, !record.fileName.contains("/") else { return nil }
        return (record.source == .user ? directories.userImages : directories.cache).appendingPathComponent(record.fileName)
    }

    /// What the wall may use for a key right now. Expiry dates are honoured: an expired record is never `ready`.
    public func lookup(key: String) -> ArtworkLookup {
        lock.lock(); defer { lock.unlock() }
        guard let record = recordsLocked([key])[key] else { return .missing }
        let now = clock()
        if record.source == .miss {
            return record.isExpired(at: now) ? .missing : .knownMiss(record)
        }
        if record.isExpired(at: now) { return .expired(record) }
        guard let url = fileURL(for: record), fileManager.fileExists(atPath: url.path) else {
            // The file was removed behind our back: forget the record unless the user's choice hangs on it.
            if !record.userLocked { _ = try? database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)]) }
            return .missing
        }
        return .ready(record, url)
    }

    // MARK: Writing artwork

    func refreshGeneratedStamp(_ existing: ArtworkRecord, stamp: String, renewedOnlineAttempt: Bool,
                               generation: Int, frameToken: Int) -> ArtworkRecord? {
        lock.withLock {
            guard frameWorkEnabled, frameWorkEpoch == frameToken, generation == clears.value,
                  var current = recordsLocked([existing.titleKey])[existing.titleKey],
                  current.source == .generated, current.fileName == existing.fileName,
                  current.sourceStamp == existing.sourceStamp, !current.userLocked else { return nil }
            current.sourceStamp = stamp
            if renewedOnlineAttempt { current.fetchedAt = clock() }
            do {
                try database.run("UPDATE artwork SET source_stamp = ?, fetched_at = ? WHERE title_key = ?",
                                 [.text(stamp), .real(current.fetchedAt.timeIntervalSince1970), .text(current.titleKey)])
                return current
            } catch { return nil }
        }
    }

    /// Stores a fetched, extracted or generated picture for a key (not for user images or misses).
    @discardableResult
    public func store(_ image: NormalizedArtwork, key: String, source: ArtworkSource, provider: String = "", providerID: String = "",
                      expiresAt: Date? = nil, sourceStamp: String = "", contentFacts: PosterContentFacts? = nil,
                      matchedTitle: String? = nil, matchedYear: Int? = nil,
                      ifGeneration expected: Int? = nil, ifFrameToken frameToken: Int? = nil) throws -> ArtworkRecord {
        guard source != .user, source != .miss, !key.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        if let expected, expected != clears.value { throw ArtworkStoreError.cleared }
        if let frameToken, !frameWorkEnabled || frameToken != frameWorkEpoch { throw ArtworkStoreError.cleared }
        let existing = recordsLocked([key])[key]
        if let existing, existing.userLocked {
            if existing.source == .user { throw ArtworkStoreError.locked }
            // A chosen match stays that match: only the same provider id may refresh its picture.
            if existing.provider != provider || existing.providerID != providerID { throw ArtworkStoreError.locked }
        }
        let name = try write(image, key: key, into: directories.cache)
        let now = clock()
        // The facts and matched title belong to the matched online entry: refreshing the same provider id without new values keeps the stored ones.
        let sameTitle = existing.map { $0.provider == provider && $0.providerID == providerID && !provider.isEmpty } ?? false
        let facts = contentFacts ?? (sameTitle ? existing?.contentFacts : nil)
        let normalizedTitle = Self.nonEmpty(matchedTitle) ?? (sameTitle ? existing?.matchedTitle : nil)
        let resolvedYear = matchedYear ?? (sameTitle ? existing?.matchedYear : nil)
        let record = ArtworkRecord(titleKey: key, source: source, provider: provider, providerID: providerID, fileName: name,
                                   fileSize: Int64(image.data.count), width: image.width, height: image.height, sourceStamp: sourceStamp,
                                   fetchedAt: now, expiresAt: expiresAt, attempts: 0, userLocked: existing?.userLocked ?? false, lastUsedAt: now,
                                   contentFacts: facts, matchedTitle: normalizedTitle, matchedYear: resolvedYear)
        do { try upsert(record) } catch {
            try? fileManager.removeItem(at: directories.cache.appendingPathComponent(name))
            throw error
        }
        removeFile(of: existing, except: name)
        return record
    }

    /// The user chose this picture for the title. Kept in Application Support until reverted.
    @discardableResult
    public func setUserImage(_ image: NormalizedArtwork, key: String) throws -> ArtworkRecord {
        guard !key.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        let existing = recordsLocked([key])[key]
        let name = try write(image, key: key, into: directories.userImages)
        let now = clock()
        let record = ArtworkRecord(titleKey: key, source: .user, provider: "", providerID: "", fileName: name, fileSize: Int64(image.data.count),
                                   width: image.width, height: image.height, sourceStamp: "", fetchedAt: now, expiresAt: nil, attempts: 0,
                                   userLocked: true, lastUsedAt: now)
        do { try upsert(record) } catch {
            try? fileManager.removeItem(at: directories.userImages.appendingPathComponent(name))
            throw error
        }
        removeFile(of: existing, except: name)
        return record
    }

    /// Back to automatic artwork: the user's image and the lock are removed.
    public func revertUserChoice(key: String) throws {
        lock.lock(); defer { lock.unlock() }
        let existing = recordsLocked([key])[key]
        try database.run("DELETE FROM artwork WHERE title_key = ?", [.text(key)])
        removeFile(of: existing, except: nil)
    }

    /// The user picked a candidate (provider and id); the automatic work keeps to it. The picture comes with a later `store`.
    public func lockMatch(key: String, provider: String, providerID: String,
                          contentFacts: PosterContentFacts? = nil,
                          matchedTitle: String? = nil, matchedYear: Int? = nil) throws {
        guard !key.isEmpty, !provider.isEmpty, !providerID.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        let existing = recordsLocked([key])[key]
        if existing?.source == .user { throw ArtworkStoreError.locked }
        removeFile(of: existing, except: nil)
        let now = clock()
        try upsert(ArtworkRecord(titleKey: key, source: .online, provider: provider, providerID: providerID, fileName: "", fileSize: 0, width: 0,
                                 height: 0, sourceStamp: "", fetchedAt: now, expiresAt: now, attempts: 0, userLocked: true, lastUsedAt: now,
                                 contentFacts: contentFacts, matchedTitle: Self.nonEmpty(matchedTitle), matchedYear: matchedYear))
    }

    /// Remembers that nothing was found, so the title is not asked about again until `retryAfter` has passed.
    public func recordMiss(key: String, retryAfter: TimeInterval = ArtworkExpiry.miss) throws {
        guard !key.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        let existing = recordsLocked([key])[key]
        if let existing, existing.userLocked || (existing.source != .miss && !existing.isExpired(at: clock())) { throw ArtworkStoreError.locked }
        let now = clock()
        removeFile(of: existing, except: nil)
        try upsert(ArtworkRecord(titleKey: key, source: .miss, provider: "", providerID: "", fileName: "", fileSize: 0, width: 0, height: 0,
                                 sourceStamp: "", fetchedAt: now, expiresAt: now.addingTimeInterval(retryAfter), attempts: (existing?.attempts ?? 0) + 1,
                                 userLocked: false, lastUsedAt: now))
    }

    /// Notes that the wall showed these titles (for least-recently-used trimming).
    public func markUsed(keys: [String]) {
        guard !keys.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let stamp = clock().timeIntervalSince1970
        var remaining = keys[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            _ = try? database.run("UPDATE artwork SET last_used_at = ? WHERE title_key IN (\(marks))", [.real(stamp)] + chunk.map { .text($0) })
        }
    }

    // MARK: Expiry, trimming, clearing

    /// Deletes automatic records (and their files) whose expiry date has passed. A user lock keeps its record.
    @discardableResult
    public func purgeExpired() -> Int {
        lock.lock(); defer { lock.unlock() }
        let now = clock().timeIntervalSince1970
        guard let rows = try? database.query("SELECT * FROM artwork WHERE expires_at IS NOT NULL AND expires_at <= ? AND source != 'user'", [.real(now)]) else { return 0 }
        var removed = 0
        for row in rows {
            guard let record = Self.record(from: row) else { continue }
            removeFile(of: record, except: nil)
            if record.userLocked {
                _ = try? database.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0 WHERE title_key = ?", [.text(record.titleKey)])
            } else {
                _ = try? database.run("DELETE FROM artwork WHERE title_key = ?", [.text(record.titleKey)])
            }
            removed += 1
        }
        return removed
    }

    public var cacheBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((try? database.scalarInt("SELECT COALESCE(SUM(file_size), 0) FROM artwork WHERE source != 'user' AND file != ''")) ?? 0)
    }

    /// Least recently used first, until the cache is at most 80 % of the limit. Files nobody refers to go too.
    public func trimCache() {
        lock.lock(); defer { lock.unlock() }
        sweepOrphans()
        let total = Int((try? database.scalarInt("SELECT COALESCE(SUM(file_size), 0) FROM artwork WHERE source != 'user' AND file != ''")) ?? 0)
        guard total > cacheLimit, let rows = try? database.query("SELECT * FROM artwork WHERE source != 'user' AND file != '' ORDER BY last_used_at ASC, fetched_at ASC") else { return }
        var size = total
        let target = cacheLimit * 4 / 5
        for row in rows where size > target {
            guard let record = Self.record(from: row) else { continue }
            removeFile(of: record, except: nil)
            size -= Int(record.fileSize)
            if record.userLocked {
                _ = try? database.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0, expires_at = ? WHERE title_key = ?",
                                      [.real(clock().timeIntervalSince1970), .text(record.titleKey)])
            } else {
                _ = try? database.run("DELETE FROM artwork WHERE title_key = ?", [.text(record.titleKey)])
            }
        }
    }

    /// 清除缩略图缓存: every poster file in the cache folder goes. Records of automatic artwork are dropped;
    /// a match the user chose keeps its provider id (and is fetched again).
    public func clearCache() {
        lock.lock(); defer { lock.unlock() }
        clearDetailCache()
        DriveFrameCache.clear(in: directories)
        cancelRemoteSamplesLocked()
        try? fileManager.removeItem(at: playbackFramesDirectory)
        retireCacheFolder(directories.cache)
        _ = try? database.run("DELETE FROM artwork WHERE source != 'user' AND user_locked = 0")
        _ = try? database.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0, expires_at = ? WHERE source != 'user' AND user_locked = 1",
                              [.real(clock().timeIntervalSince1970)])
    }

    /// Clears the posters that came from an online service ("clear downloaded posters" in Settings): their files and records
    /// go (a match the user chose keeps its provider id and is fetched again). Posters that were drawn or found next to the
    /// file stay. Returns how many records were removed.
    @discardableResult
    public func clearOnlineArtwork() -> Int {
        lock.lock(); defer { lock.unlock() }
        clearDetailCache()
        DriveFrameCache.clear(in: directories)
        cancelRemoteSamplesLocked()
        guard let rows = try? database.query("SELECT * FROM artwork WHERE source = 'online'") else { return 0 }
        for row in rows {
            guard let record = Self.record(from: row) else { continue }
            removeFile(of: record, except: nil)
            if record.userLocked {
                _ = try? database.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0, expires_at = ? WHERE title_key = ?",
                                      [.real(clock().timeIntervalSince1970), .text(record.titleKey)])
            } else {
                _ = try? database.run("DELETE FROM artwork WHERE title_key = ?", [.text(record.titleKey)])
            }
        }
        return rows.count
    }

    /// One title leaves the recent list: the identification rows of its files and the automatic artwork of its keys go
    /// (an image or a match the user chose stays). Work for this title that is running right now may still write one record
    /// afterwards; the cache trimming removes it, and it is not shown because the title is not in the recent list.
    public func forget(mediaIDs: [Int64], titleKeys: [String]) {
        lock.lock(); defer { lock.unlock() }
        var remaining = mediaIDs[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            _ = try? database.run("DELETE FROM media_identity WHERE media_id IN (\(marks))", chunk.map { .integer($0) })
        }
        for record in recordsLocked(titleKeys).values where !record.userLocked && record.source != .user {
            removeFile(of: record, except: nil)
            _ = try? database.run("DELETE FROM artwork WHERE title_key = ?", [.text(record.titleKey)])
        }
    }

    /// 清除播放历史: all identification rows, and every artwork record and file that is not a user's own image.
    public func clearAutomatic() throws {
        lock.lock(); defer { lock.unlock() }
        clearDetailCache()
        DriveFrameCache.clear(in: directories)
        cancelRemoteSamplesLocked()
        // Playback frames are small and bounded. Delete them before returning, including when SQL fails.
        try? fileManager.removeItem(at: playbackFramesDirectory)
        try database.transaction {
            try database.run("DELETE FROM media_identity")
            try database.run("DELETE FROM artwork WHERE source != 'user'")
        }
        retireCacheFolder(directories.cache)
    }

    private func clearDetailCache() {
        clears.increment { retireCacheFolder(directories.titleDetails, removeNowOnFailure: true) }
    }

    // MARK: Files

    private func write(_ image: NormalizedArtwork, key: String, into folder: URL) throws -> String {
        guard image.fileExtension == "jpg" || image.fileExtension == "png", !image.data.isEmpty else { throw ArtworkStoreError.unsupported }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let digest = SHA256.hash(data: Data(key.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
            let name = digest + "-" + String(UInt32.random(in: 0...UInt32.max), radix: 16) + "." + image.fileExtension
            try image.data.write(to: folder.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            throw ArtworkStoreError.fileWriteFailed
        }
    }

    private func removeFile(of record: ArtworkRecord?, except keep: String?) {
        guard let record, !record.fileName.isEmpty, record.fileName != keep, let url = fileURL(for: record) else { return }
        try? fileManager.removeItem(at: url)
    }

    /// Takes the cache folder out of use with one rename and deletes it on a background queue, so clearing never
    /// waits for thousands of file deletions (the caller may be the main actor). The folder is made again by the
    /// next write. A folder left behind by a quit in the middle is removed at the next start.
    private func retireCacheFolder(_ folder: URL, removeNowOnFailure: Bool = false) {
        guard fileManager.fileExists(atPath: folder.path) else { return }
        let retired = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + Self.retiredMarker + UUID().uuidString, isDirectory: true)
        do {
            try fileManager.moveItem(at: folder, to: retired)
        } catch {
            if removeNowOnFailure {
                try? fileManager.removeItem(at: folder)
                return
            }
            // Could not rename: fall back to deleting the files one by one, still off this thread.
            let urls = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            DispatchQueue.global(qos: .utility).async { for url in urls { try? FileManager.default.removeItem(at: url) } }
            return
        }
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: retired) }
    }

    private static let retiredMarker = ".retired-"

    private func removeRetiredFolders(for folder: URL) {
        let parent = folder.deletingLastPathComponent()
        let prefix = folder.lastPathComponent + Self.retiredMarker
        guard let urls = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        let stale = urls.filter { $0.lastPathComponent.hasPrefix(prefix) }
        guard !stale.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { for url in stale { try? FileManager.default.removeItem(at: url) } }
    }

    private func sweepOrphans() {
        guard let urls = try? fileManager.contentsOfDirectory(at: directories.cache, includingPropertiesForKeys: nil), !urls.isEmpty else { return }
        let known = Set(((try? database.query("SELECT file FROM artwork WHERE file != ''")) ?? []).compactMap { $0["file"]?.stringValue })
        for url in urls where url.lastPathComponent != playbackFramesDirectory.lastPathComponent
            && url.lastPathComponent != DriveFrameCache.folderName
            && !known.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }

    // MARK: Manual placements

    public func placement(forPath path: String) -> MediaPlacementRecord? {
        guard !path.isEmpty else { return nil }
        return placements(forPaths: [path])[path]
    }

    public func placements(forPaths paths: [String]) -> [String: MediaPlacementRecord] {
        guard !paths.isEmpty else { return [:] }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return [:] }
        var result: [String: MediaPlacementRecord] = [:]
        var remaining = paths[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement WHERE path IN (\(marks))",
                                                 chunk.map { .text($0) }) else { continue }
            for row in rows {
                if let record = Self.placement(from: row) { result[record.path] = record }
            }
        }
        return result
    }

    public func placements(forSeriesKeys keys: [String]) -> [MediaPlacementRecord] {
        let nonEmpty = keys.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return [] }
        var result: [MediaPlacementRecord] = []
        var remaining = nonEmpty[...]
        while !remaining.isEmpty {
            let chunk = Array(remaining.prefix(500))
            remaining = remaining.dropFirst(chunk.count)
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard let rows = try? database.query("SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement WHERE series_key IN (\(marks))",
                                                 chunk.map { .text($0) }) else { continue }
            for row in rows {
                if let record = Self.placement(from: row) { result.append(record) }
            }
        }
        return result
    }

    public func allPlacements() -> [String: MediaPlacementRecord] {
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable,
              let rows = try? database.query("SELECT path, role, series_key, tmdb_ref, updated_at FROM media_placement") else { return [:] }
        var result: [String: MediaPlacementRecord] = [:]
        for row in rows {
            if let record = Self.placement(from: row) { result[record.path] = record }
        }
        return result
    }

    public var placementCount: Int {
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return 0 }
        return Int((try? database.scalarInt("SELECT COUNT(*) FROM media_placement")) ?? 0)
    }

    @discardableResult
    public func setPlacement(path: String, role: MediaPlacementRole, seriesKey: String? = nil, tmdbRef: String? = nil,
                             persistHistory: Bool = true) throws -> MediaPlacementRecord {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        guard !path.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { throw ArtworkStoreError.notMigrated }
        let now = clock()
        let normalizedSeries = Self.nonEmpty(seriesKey)
        let normalizedRef = Self.nonEmpty(tmdbRef)
        let record = MediaPlacementRecord(path: path, role: role, seriesKey: normalizedSeries, tmdbRef: normalizedRef, updatedAt: now)
        try database.run("""
            INSERT INTO media_placement (path, role, series_key, tmdb_ref, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET role=excluded.role, series_key=excluded.series_key,
                tmdb_ref=excluded.tmdb_ref, updated_at=excluded.updated_at
            """, [.text(record.path), .text(record.role.rawValue),
                  record.seriesKey.map(SQLiteValue.text) ?? .null,
                  record.tmdbRef.map(SQLiteValue.text) ?? .null,
                  .real(record.updatedAt.timeIntervalSince1970)])
        return record
    }

    public func setPlacements(paths: [String], role: MediaPlacementRole, seriesKey: String? = nil, tmdbRef: String? = nil,
                              preserveExistingTMDBRef: Bool = false, persistHistory: Bool = true) throws {
        guard persistHistory else { throw ArtworkStoreError.historyOff }
        let valid = paths.filter { !$0.isEmpty }
        guard !valid.isEmpty else { throw ArtworkStoreError.unsupported }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { throw ArtworkStoreError.notMigrated }
        let now = clock().timeIntervalSince1970
        let normalizedSeries = Self.nonEmpty(seriesKey)
        let explicitRef = Self.nonEmpty(tmdbRef)
        try database.transaction {
            for path in valid {
                let effectiveRef: String?
                if explicitRef != nil {
                    effectiveRef = explicitRef
                } else if preserveExistingTMDBRef {
                    let existing = (try? database.query("SELECT tmdb_ref FROM media_placement WHERE path = ? LIMIT 1", [.text(path)]))?.first
                    effectiveRef = Self.nonEmpty(existing?["tmdb_ref"]?.stringValue)
                } else {
                    effectiveRef = nil
                }
                try database.run("""
                    INSERT INTO media_placement (path, role, series_key, tmdb_ref, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET role=excluded.role, series_key=excluded.series_key,
                        tmdb_ref=excluded.tmdb_ref, updated_at=excluded.updated_at
                    """, [.text(path), .text(role.rawValue),
                          normalizedSeries.map(SQLiteValue.text) ?? .null,
                          effectiveRef.map(SQLiteValue.text) ?? .null,
                          .real(now)])
            }
        }
    }

    /// Removes one manual placement row. Always allowed even when play history is off, since deleting
    /// stored state never records new history.
    public func removePlacement(forPath path: String, persistHistory: Bool = true) throws {
        try removePlacements(forPaths: [path], persistHistory: persistHistory)
    }

    /// Removes manual placement rows for `paths`. Always allowed even when play history is off, since deleting
    /// stored state never records new history.
    public func removePlacements(forPaths paths: [String], persistHistory: Bool = true) throws {
        _ = persistHistory
        let valid = paths.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return }
        try database.transaction {
            var remaining = valid[...]
            while !remaining.isEmpty {
                let chunk = Array(remaining.prefix(500))
                remaining = remaining.dropFirst(chunk.count)
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                try database.run("DELETE FROM media_placement WHERE path IN (\(marks))", chunk.map { .text($0) })
            }
        }
    }

    /// Deletes every row in `media_placement` (used by Settings › 清除手动归类).
    /// Always allowed even when play history is off, since deleting stored state never records new history.
    @discardableResult
    public func clearAllPlacements() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard hasPlacementTable else { return 0 }
        let before = Int((try? database.query("SELECT COUNT(*) AS c FROM media_placement"))?.first?["c"]?.intValue ?? 0)
        try database.run("DELETE FROM media_placement")
        return before
    }

    // MARK: Rows

    private func upsert(_ record: ArtworkRecord) throws {
        var columns = ["title_key", "source", "provider", "provider_id", "file", "file_size", "width", "height",
                       "source_stamp", "fetched_at", "expires_at", "attempts", "user_locked", "last_used_at"]
        var values: [SQLiteValue] = [.text(record.titleKey), .text(record.source.rawValue), .text(record.provider), .text(record.providerID), .text(record.fileName),
                  .integer(record.fileSize), .integer(Int64(record.width)), .integer(Int64(record.height)), .text(record.sourceStamp),
                  .real(record.fetchedAt.timeIntervalSince1970), SQLiteValue.date(record.expiresAt), .integer(Int64(record.attempts)),
                  .integer(record.userLocked ? 1 : 0), .real(record.lastUsedAt.timeIntervalSince1970)]
        if hasContentColumns {
            let factCols = record.contentFacts?.columnValues
            columns.append(contentsOf: ["content_media", "content_genres"])
            values.append(factCols.map { .text($0.media) } ?? .null)
            values.append(factCols.map { .text($0.genres) } ?? .null)
        }
        if hasMatchedTitleColumns {
            columns.append(contentsOf: ["matched_title", "matched_year"])
            values.append(Self.nonEmpty(record.matchedTitle).map(SQLiteValue.text) ?? .null)
            values.append(Self.optional(record.matchedYear))
        }
        let colList = columns.joined(separator: ", ")
        let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        let updates = columns.dropFirst().map { "\($0)=excluded.\($0)" }.joined(separator: ", ")
        try database.run("INSERT INTO artwork (\(colList)) VALUES (\(placeholders)) ON CONFLICT(title_key) DO UPDATE SET \(updates)", values)
    }

    private static func record(from row: [String: SQLiteValue]) -> ArtworkRecord? {
        guard let key = row["title_key"]?.stringValue, let raw = row["source"]?.stringValue, let source = ArtworkSource(rawValue: raw) else { return nil }
        let matchedYear: Int? = row["matched_year"].flatMap { value in
            if case .null = value { return nil }
            return value.intValue.map(Int.init)
        }
        return ArtworkRecord(titleKey: key, source: source, provider: row["provider"]?.stringValue ?? "", providerID: row["provider_id"]?.stringValue ?? "",
                             fileName: row["file"]?.stringValue ?? "", fileSize: row["file_size"]?.intValue ?? 0,
                             width: Int(row["width"]?.intValue ?? 0), height: Int(row["height"]?.intValue ?? 0), sourceStamp: row["source_stamp"]?.stringValue ?? "",
                             fetchedAt: Date(timeIntervalSince1970: row["fetched_at"]?.doubleValue ?? 0),
                             expiresAt: row["expires_at"].flatMap { value -> Date? in if case .null = value { return nil }; return value.doubleValue.map { Date(timeIntervalSince1970: $0) } },
                             attempts: Int(row["attempts"]?.intValue ?? 0), userLocked: (row["user_locked"]?.intValue ?? 0) != 0,
                             lastUsedAt: Date(timeIntervalSince1970: row["last_used_at"]?.doubleValue ?? 0),
                             contentFacts: PosterContentFacts.fromColumns(media: row["content_media"]?.stringValue, genres: row["content_genres"]?.stringValue),
                             matchedTitle: Self.nonEmpty(row["matched_title"]?.stringValue),
                             matchedYear: matchedYear)
    }

    static func placement(from row: [String: SQLiteValue]) -> MediaPlacementRecord? {
        guard let path = row["path"]?.stringValue, !path.isEmpty,
              let rawRole = row["role"]?.stringValue,
              let role = MediaPlacementRole(rawValue: rawRole) else { return nil }
        return MediaPlacementRecord(
            path: path,
            role: role,
            seriesKey: Self.nonEmpty(row["series_key"]?.stringValue),
            tmdbRef: Self.nonEmpty(row["tmdb_ref"]?.stringValue),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"]?.doubleValue ?? 0)
        )
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func identity(from row: [String: SQLiteValue]) -> MediaIdentityRecord? {
        guard let id = row["media_id"]?.intValue else { return nil }
        func int(_ name: String) -> Int? { row[name].flatMap { if case .null = $0 { return nil }; return $0.intValue.map(Int.init) } }
        var record = MediaIdentityRecord(mediaID: id, parsed: ParsedMediaTitle())
        record.title = row["title"]?.stringValue ?? ""
        record.alternateTitle = row["alt_title"]?.stringValue ?? ""
        record.year = int("year"); record.season = int("season"); record.seasonEnd = int("season_end")
        record.episode = int("episode"); record.episodeEnd = int("episode_end")
        record.kind = MediaTitleKind(rawValue: row["kind"]?.stringValue ?? "") ?? .unknown
        record.guess = MediaKindGuess(rawValue: row["guess"]?.stringValue ?? "") ?? .unknown
        record.seriesKey = row["series_key"]?.stringValue ?? ""
        record.providerIDs = decode(ids: row["provider_ids"]?.stringValue ?? "")
        record.source = IdentitySource(rawValue: row["source"]?.stringValue ?? "") ?? .name
        record.identifiedAt = Date(timeIntervalSince1970: row["identified_at"]?.doubleValue ?? 0)
        record.fileSize = row["file_size"]?.intValue ?? 0
        let modified = row["file_modified"]?.doubleValue ?? 0
        record.fileModified = modified > 0 ? Date(timeIntervalSince1970: modified) : nil
        return record
    }

    private static func optional(_ value: Int?) -> SQLiteValue { value.map { .integer(Int64($0)) } ?? .null }

    private static func encode(ids: [String: String]) -> String {
        ids.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    private static func decode(ids: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in ids.split(separator: ",") {
            let pair = part.split(separator: ":", maxSplits: 1).map(String.init)
            if pair.count == 2 { result[pair[0]] = pair[1] }
        }
        return result
    }
}

/// A counter per database file, shared by all `ArtworkStore` objects that open it.
final class ClearCounter: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counters: [String: ClearCounter] = [:]

    static func shared(forPath path: String) -> ClearCounter {
        lock.lock(); defer { lock.unlock() }
        if let existing = counters[path] { return existing }
        let made = ClearCounter()
        counters[path] = made
        return made
    }

    private let guardLock = NSLock()
    private var count = 0
    var value: Int { guardLock.lock(); defer { guardLock.unlock() }; return count }
    func increment(clearing: () -> Void) {
        guardLock.lock(); defer { guardLock.unlock() }
        count += 1
        clearing()
    }

    func withGeneration<Value>(_ expected: Int, _ work: () -> Value?) -> Value? {
        guardLock.lock(); defer { guardLock.unlock() }
        guard expected == count else { return nil }
        return work()
    }
}
