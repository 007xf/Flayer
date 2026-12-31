import Foundation
import Testing
@testable import Flayer

/// All test media are short inert markers. No URLSession, registered providers, mounted
/// drives, player, user preferences, or default library is used by this suite.
@Suite("Cinema backend")
@MainActor
struct CinemaBackendTests {
    private let fm = FileManager.default
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let marker = Data("inert cinema test marker".utf8)

    private func scratch() throws -> URL {
        try directory(fm.temporaryDirectory, "cinema-" + UUID().uuidString).resolvingSymlinksInPath()
    }

    private func directory(_ root: URL, _ name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @discardableResult
    private func video(_ root: URL, _ name: String) throws -> URL {
        let file = root.appendingPathComponent(name)
        try marker.write(to: file)
        return file
    }

    private func library(_ root: URL) -> MediaLibrary {
        MediaLibrary(databaseURL: root.appendingPathComponent("test.sqlite"), drives: RemoteDriveRegistry())
    }

    private func creatorEntry() -> CinemaEntry {
        let feed = CreatorFeedListing(id: UUID(), name: "Studio", itemCount: 1)
        let item = CreatorItemListing(id: "curated-item", title: "Short", date: start,
                                      hasMedia: true, canOpenOriginal: true)
        return .creator(CinemaCreatorSnapshot(feed: feed, item: item))
    }

    @Test func precedenceGenreAliasesParserAndConservativeBadges() {
        var item = CinemaEntry.vod(CinemaVODSnapshot(titleKey: "a", title: "Title", typeName: "動作片"))
        #expect(CinemaCategorizer.category(for: item) == .movie)
        item.category = .series
        #expect(CinemaCategorizer.category(for: item) == .series)
        item.genres = ["tmdb:16"]
        #expect(CinemaCategorizer.category(for: item) == .anime)
        #expect(CinemaCategorizer.genreName("tmdb:28") == FL("动作"))
        #expect(CinemaCategorizer.genreName("10765") == FL("科幻与奇幻"))
        #expect(CinemaCategorizer.genreName("Independent") == "Independent")
        item.genres = ["99"]
        #expect(CinemaCategorizer.category(for: item) == .documentary)
        item.genres = ["動畫"]
        #expect(CinemaCategorizer.category(for: item, override: .other) == .other)
        #expect(CinemaCategorizer.category(for: item) == .anime)
        #expect(CinemaCategorizer.category(for: creatorEntry()) == .creatorVideo)
        for (name, category) in [("紀錄片", CinemaMediaCategory.documentary),
                                 ("日本動漫", .anime), ("連續劇", .series)] {
            let entry = CinemaEntry.vod(CinemaVODSnapshot(titleKey: name, title: "Title", typeName: name))
            #expect(CinemaCategorizer.category(for: entry) == category)
        }
        let series = CinemaEntry(id: "s", relativePath: "Harbor.S02E04.mkv", title: "Harbor")
        #expect(CinemaCategorizer.category(for: series) == .series)
        var film = CinemaEntry(id: "f", relativePath: "Harbor.2020.2160p.HDR10.AAC.mkv", title: "Harbor")
        #expect(CinemaCategorizer.category(for: film) == .movie)
        #expect(CinemaCategorizer.badges(for: film) == ["2160p", "HDR10", "AAC"])
        film.videoHeight = 720
        film.hasHDR = false
        film.audioCodec = "flac"
        #expect(CinemaCategorizer.badges(for: film) == ["720p", "FLAC"])
        let vague = CinemaEntry(id: "v", relativePath: "4K/HDR/Not1080p.NoHDR.NoAAC.mkv", title: "Vague")
        #expect(CinemaCategorizer.badges(for: vague).isEmpty)
        let named = CinemaEntry(id: "n", relativePath: "Atmos.2020.mkv", title: "Atmos")
        #expect(CinemaCategorizer.badges(for: named).isEmpty)
    }

    @Test func movieAndEpisodeCopiesKeepAlternatesAndPreferTheCorrectAvailableUnit() throws {
        var usb = CinemaSource(id: "u", kind: .removableVolume, name: "USB", path: "Video", volumeName: "Disk")
        let dav = CinemaSource(id: "d", kind: .webDAV, name: "DAV", path: "https://dav.invalid/Video/")
        let local = CinemaSource(id: "l", kind: .localFolder, name: "Local", path: "/synthetic")
        let film = CinemaEntry(id: "uf", sourceID: usb.id, title: "Harbor", year: 2018, isFilm: true)
        let copy = CinemaEntry(id: "df", sourceID: dav.id, title: "Harbor", year: 2018, isFilm: true,
                               providerID: "tmdb:movie:5")
        let one = CinemaEntry(id: "d1", sourceID: dav.id, title: "Harbor", year: 2018, season: 1, episode: 1)
        let two = CinemaEntry(id: "d2", sourceID: dav.id, title: "Harbor", year: 2018, season: 1, episode: 2,
                              lastPlayedAt: start, duration: 150, resumePosition: 60)
        let secondCopy = CinemaEntry(id: "u2", sourceID: usb.id, title: "Harbor", year: 2018, season: 1, episode: 2,
                                     stableURL: URL(fileURLWithPath: "/synthetic/Harbor.S01E02.mkv"), duration: 150)
        var input = CinemaCatalogInput(sources: [usb, dav], entries: [one, copy, two, secondCopy, film, film])
        let snapshot = CinemaCatalogBuilder.build(input)
        #expect(snapshot.allTitles.count == 2)
        let movie = try #require(snapshot.allTitles.first { $0.category == .movie })
        #expect(movie.primaryEntryID == "uf")
        #expect(movie.alternateSources.map(\.id) == ["df"])
        let show = try #require(snapshot.continueWatching.first)
        #expect(show.episodeCount == 2 && show.entries.count == 3)
        #expect(show.primaryEntryID == "u2" && show.watchProgress == 0.4)
        #expect(show.alternateSources.map(\.id) == ["d2"])
        #expect(snapshot.heroCandidates.first?.id == show.id)
        #expect(show.asHomeTitle()?.resumeStartTime == 60)
        input.preferences[movie.id] = CinemaTitlePreference(titleID: movie.id, isPinned: true)
        usb.isOnline = false
        input.sources = [usb, dav]
        let disconnected = CinemaCatalogBuilder.build(input)
        let fallback = try #require(disconnected.allTitles.first { $0.id == movie.id })
        #expect(fallback.primaryEntryID == "df" && fallback.isPinned)
        #expect(disconnected.continueWatching.first?.primaryEntryID == "d2")
        #expect(fallback.entries.first { $0.id == "uf" }?.availability == .offlineVolume(volumeName: "Disk"))
        input.sources.append(local)
        input.entries.append(CinemaEntry(id: "lf", sourceID: local.id, title: "Harbor", year: 2018, isFilm: true))
        let final = CinemaCatalogBuilder.build(input)
        #expect(final.allTitles.first { $0.id == movie.id }?.primaryEntryID == "lf")
        input.entries.reverse()
        #expect(CinemaCatalogBuilder.build(input) == final)
    }

    @Test func ambiguousIdentityAndOfflineEpisodeCannotHijackAnotherCopy() throws {
        let entries = [
            CinemaEntry(id: "a", title: "Sky", year: 2010, isFilm: true, providerID: "tmdb:movie:1"),
            CinemaEntry(id: "b", title: "Sky", year: 2010, isFilm: true, providerID: "tmdb:movie:2"),
            CinemaEntry(id: "c", title: "Sky", year: 2010, isFilm: true),
            CinemaEntry(id: "d", title: "Sky", year: 2020, isFilm: true),
            CinemaEntry(id: "s1", title: "Sky", season: 1, episode: 1, isAvailable: false,
                        lastPlayedAt: start, duration: 120, resumePosition: 60),
            CinemaEntry(id: "s2", title: "Sky", season: 1, episode: 2)
        ]
        let result = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: entries))
        #expect(result.allTitles.count == 5)
        let series = try #require(result.allTitles.first { $0.category == .series })
        #expect(series.primaryEntryID == "s2")
        #expect(series.watchProgress == nil && result.continueWatching.isEmpty)
        let active = CinemaEntry(id: "older", title: "Final", isFilm: true, lastPlayedAt: start,
                                 duration: 120, resumePosition: 60)
        let finished = CinemaEntry(id: "newer", title: "Final", isFilm: true,
                                   lastPlayedAt: start.addingTimeInterval(5), duration: 120, watched: true)
        let complete = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: [active, finished]))
        #expect(complete.continueWatching.isEmpty && complete.allTitles.first?.watchProgress == 1)
    }

    @Test func collectionNeedsMultipleDistinctPartsAndRetainsEachHomeTitle() throws {
        let first = CinemaEntry(id: "p1", relativePath: "A.mkv", mediaID: 21, title: "A", year: 2010,
                                isFilm: true, providerID: "tmdb:movie:1", collectionIDs: ["2"],
                                collectionNames: ["Arc"], stableURL: URL(fileURLWithPath: "/synthetic/A.mkv"))
        let duplicate = CinemaEntry(id: "p1b", title: "Alt", isFilm: true, providerID: "tmdb:movie:1",
                                    collectionIDs: ["2"])
        let second = CinemaEntry(id: "p2", relativePath: "B.mkv", mediaID: 22, title: "B", year: 2020,
                                 isFilm: true, providerID: "tmdb:movie:3", lastPlayedAt: start,
                                 collectionIDs: ["2"], collectionNames: ["Arc"],
                                 stableURL: URL(fileURLWithPath: "/synthetic/B.mkv"), duration: 200, resumePosition: 75)
        let oneFilm = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: [duplicate, first]))
        #expect(oneFilm.allTitles.count == 1 && oneFilm.allTitles[0].memberFilms.isEmpty)
        let result = CinemaCatalogBuilder.build(CinemaCatalogInput(entries: [second, first, duplicate]))
        let tile = try #require(result.allTitles.first)
        #expect(result.allTitles.count == 1 && tile.category == .collection)
        #expect(tile.title == "Arc" && tile.memberFilms.map(\.title) == ["A", "B"])
        #expect(tile.primaryEntryID == "p2" && tile.watchProgress == 0.375)
        #expect(tile.badges.first == HomeCaption.collection(count: 2).text)
        let home = try #require(tile.asHomeTitle())
        #expect(home.isCollection && home.caption == .collection(count: 2))
        #expect(home.resumeItem.id == 22 && home.memberFilms.count == 2)
        #expect(result.shelves.contains { $0.kind == .collections })
        let search = CinemaCatalogBuilder.filtered(result.allTitles, by: CinemaFilter(query: "B 2020"))
        #expect(search.map(\.id) == [tile.id])
    }

    @Test func typedShelvesBoundedHeroOverridesAndCJKFilters() throws {
        let source = CinemaSource(id: "lib", kind: .localFolder, name: "Library", path: "/synthetic")
        let poster = URL(string: "https://images.invalid/cover.jpg")
        let entries = [
            CinemaEntry(id: "1", sourceID: source.id, title: "銀河 ÉTÉ", year: 2020, isFilm: true,
                        genres: ["Sci-Fi", "sci-fi"], posterURL: poster, addedAt: start),
            CinemaEntry(id: "2", sourceID: source.id, title: "Film 10", year: 2015, isFilm: true,
                        genres: ["Sci-Fi"], addedAt: start.addingTimeInterval(10), isFavorite: true),
            CinemaEntry(id: "3", sourceID: source.id, title: "Film 2", year: 2022, isFilm: true,
                        genres: ["Rare"], addedAt: start.addingTimeInterval(20)),
            CinemaEntry(id: "4", sourceID: source.id, title: "Season", season: 1, episode: 1,
                        lastPlayedAt: start, duration: 100, resumePosition: 25),
            CinemaEntry(id: "5", sourceID: source.id, title: "Season", season: 1, episode: 2),
            CinemaEntry(id: "6", sourceID: source.id, title: "Motion", isFilm: true, genres: ["16"]),
            CinemaEntry.vod(CinemaVODSnapshot(titleKey: "v", title: "Stream", typeName: "電影")),
            creatorEntry()
        ]
        var input = CinemaCatalogInput(sources: [source], entries: entries)
        let row = try #require(CinemaCatalogBuilder.build(input).allTitles.first { $0.primaryEntryID == "1" })
        input.preferences[row.id] = CinemaTitlePreference(titleID: row.id, isPinned: true,
                                                         category: .documentary, tags: ["經典"])
        let snapshot = CinemaCatalogBuilder.build(input)
        #expect(snapshot.allTitles.count == 7)
        #expect(snapshot.heroCandidates.count == 5 && Set(snapshot.heroCandidates.map(\.id)).count == 5)
        #expect(snapshot.heroCandidates.first?.title.title == "Season")
        #expect(snapshot.heroCandidates.dropFirst().first?.id == row.id)
        #expect(snapshot.shelves.allSatisfy { !$0.titles.isEmpty })
        let expected: [CinemaShelfKind] = [.continueWatching, .myList, .recentlyAdded, .movies, .series, .anime,
                                          .creatorPicks, .vodPicks, .unwatched,
                                          .source(id: source.id, name: source.name, kind: source.kind)]
        let kinds = snapshot.shelves.map(\.kind)
        for kind in expected { #expect(kinds.contains(kind)) }
        #expect(snapshot.shelves.first { $0.kind == .continueWatching }?.titles == snapshot.continueWatching)
        #expect(snapshot.shelves.first { $0.kind == .myList }?.titles.count == 2)
        #expect(snapshot.shelves.first { $0.id == "source:lib" }?.titles.count == 5)
        let genres = snapshot.shelves.filter { $0.id.hasPrefix("genre:") }
        #expect(genres.count == 1 && genres.first?.titles.count == 2)
        let search = CinemaFilter(category: .documentary, genre: "SCI-FI", query: "银河 ｅｔｅ 经典")
        #expect(CinemaCatalogBuilder.build(input, filter: search).allTitles.map(\.id) == [row.id])
        let filtered = CinemaCatalogBuilder.filtered(snapshot.allTitles, by: CinemaFilter(query: "film", sortOrder: .title))
        #expect(filtered.map(\.title) == ["Film 2", "Film 10"])
        let ordered = CinemaCatalogBuilder.filtered(snapshot.allTitles, by: CinemaFilter(sortOrder: .year))
        #expect(ordered.compactMap(\.year) == [2022, 2020, 2015])
        let hidden = CinemaCatalogBuilder.build(input, persistHistory: false)
        #expect(hidden.continueWatching.isEmpty && !hidden.shelves.contains { $0.kind == .continueWatching })
        #expect(hidden.allTitles.flatMap(\.entries).allSatisfy { $0.lastPlayedAt == nil && $0.resumePosition == 0 })
        #expect(CinemaCatalogBuilder.build(CinemaCatalogInput()) == CinemaHomeSnapshot())
    }

    // MARK: Store, curation, scans and history

    private final class Volumes: CinemaVolumeProbing, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [CinemaVolume] = []
        func mountedVolumes() -> [CinemaVolume] { lock.withLock { rows } }
        func set(_ new: [CinemaVolume]) { lock.withLock { rows = new } }
    }

    private func remoteSource(_ kind: CinemaSourceKind) -> CinemaSource {
        let url: String
        let share: String
        if kind == .googleDrive || kind == .oneDrive {
            let service: CloudService = kind == .oneDrive ? .oneDrive : .googleDrive
            let address = CloudDriveAddress(service: service, accountKey: String(repeating: "a", count: 32))
            url = address.rootFolder.url.absoluteString
            share = address.driveID
        } else {
            url = "https://\(kind.rawValue.lowercased()).invalid/selected/"
            share = kind == .quarkFS ? "quarkfs" : "dav"
        }
        return CinemaSource(id: kind.rawValue, kind: kind, name: kind.rawValue, path: url, shareID: share)
    }

    @Test func schemaIsAdditiveIdempotentAndCompatibleWithVersionThree() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        try db.execute(MediaLibrary.baseSchema)
        db.userVersion = 3
        try db.run("INSERT INTO media(path,title,resume_position) VALUES('/fixture.mkv','Existing',42)")
        let before = try db.query("SELECT name, sql FROM sqlite_master ORDER BY name")
        try db.transaction {
            try CinemaSchema.migrate(db)
            try CinemaSchema.migrate(db)
        }
        let after = try db.query("SELECT name, sql FROM sqlite_master ORDER BY name")
        #expect(before.allSatisfy { after.contains($0) })
        #expect(db.userVersion == 3)
        for name in ["cinema_source", "cinema_entry", "cinema_exclusion", "cinema_title_pref"] {
            #expect(db.tableExists(name))
        }
        #expect(try db.scalarInt("SELECT resume_position FROM media WHERE title='Existing'") == 42)
        try db.run("UPDATE media SET resume_position=50 WHERE title='Existing'")
        #expect(try db.scalarInt("SELECT resume_position FROM media") == 50)
    }

    @Test func allSourceKindsCanBeRegisteredReopenedAndRemovedWithoutAlteringMedia() throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let media = try directory(root, "Films")
        let file = try video(media, "Marker.2021.mkv")
        let volumes = Volumes()
        volumes.set([CinemaVolume(uuid: "fixture", name: "Drive", root: root)])
        let resolver = CinemaVolumeResolver(probe: volumes)
        let sources: [CinemaSource] = [
            CinemaSource(kind: .localFolder, name: "Local", path: media.path),
            try resolver.source(for: media),
            CinemaSource(kind: .mountedShare, name: "Share", path: media.path),
            remoteSource(.webDAV), remoteSource(.quarkFS), remoteSource(.oneDrive), remoteSource(.googleDrive)
        ]
        let path = root.appendingPathComponent("store.sqlite").path
        let db = try SQLiteDatabase(path: path)
        let store = try CinemaStore(database: db, volumeResolver: resolver)
        for source in sources { try store.upsertSource(source) }
        try store.upsertSource(sources[0])
        db.close()
        let second = try SQLiteDatabase(path: path)
        defer { second.close() }
        let reopened = try CinemaStore(database: second, volumeResolver: resolver)
        let loaded = try reopened.loadCatalog(persistHistory: false)
        #expect(loaded.sources.count == 7)
        #expect(Set(loaded.sources.map(\.kind)) == Set(CinemaSourceKind.allCases))
        for source in sources { try reopened.removeSource(id: source.id) }
        #expect(try reopened.loadCatalog(persistHistory: false).sources.isEmpty)
        #expect(try Data(contentsOf: file) == marker)
    }

    @Test func manualCurationNeverPersistsStreamsCredentialsOrProviderEndpoints() throws {
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: Volumes()))
        let endpoint = try #require(URL(string: "https://api.invalid/path?token=endpoint-marker"))
        let transient = try #require(URL(string: "https://play.invalid/movie.m3u8?token=stream-marker"))
        let poster = try #require(URL(string: "https://poster.invalid/img.jpg?signature=poster-marker#fragment"))
        let source = VodSource(name: "Fixture", baseURL: endpoint)
        let episode = VodEpisode(number: 1, label: "Part", streamURL: transient)
        let offer = VodOffer(source: source, vodID: "12", title: "Stream", typeName: "电影",
                             lines: [VodPlayLine(index: 0, name: "Line", episodes: [episode])], detailLoaded: true)
        let title = VodTitle(id: "test", titleKey: "sample", title: "Stream", year: 2021, posterURL: poster,
                             overview: "Bearer payload-marker", offers: [offer])
        let vod = CinemaEntry.vod(CinemaVODSnapshot(title, preferredOffer: offer))
        let creator = creatorEntry()
        try store.addManualEntry(vod)
        try store.addManualEntry(creator)
        let stored = try db.query("SELECT payload FROM cinema_entry")
        #expect(stored.count == 2)
        let sentinels = ["api.invalid", "play.invalid", "endpoint-marker", "stream-marker",
                         "poster-marker", "payload-marker", "fragment"]
        for row in stored {
            let payload = try #require(row["payload"]?.dataValue)
            for sentinel in sentinels { #expect(payload.range(of: Data(sentinel.utf8)) == nil) }
        }
        let input = try store.loadCatalog(persistHistory: true)
        let snapshot = CinemaCatalogBuilder.build(input)
        #expect(snapshot.allTitles.count == 2)
        #expect(snapshot.allTitles.allSatisfy { $0.asHomeTitle() == nil })
        let saved = try #require(input.entries.compactMap(\.vod).first)
        #expect(saved.preferredSourceID == source.id && saved.episodeCount == 1)
        #expect(saved.overview == nil && saved.posterURL?.query == nil && saved.posterURL?.fragment == nil)
        #expect(input.entries.compactMap(\.creator).first == creator.creator)
        try store.removeManualEntry(id: vod.id)
        try store.removeManualEntry(id: creator.id)
        #expect(try store.loadCatalog(persistHistory: true).entries.isEmpty)
    }

    @Test func diskScansRejectEscapesAndCancellationWhileExclusionsSurviveRescans() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let media = try directory(root, "Films")
        let folder = try directory(media, "Story")
        let file = try video(folder, "Voyage.2019.mkv")
        try video(folder, ".hidden.mp4")
        try video(folder, "voice.mp3")
        try video(try directory(media, "Demo.app"), "inside.mkv")
        try video(try directory(media, ".private"), "secret.mkv")
        let outside = try directory(root, "Outside")
        let other = try video(outside, "Other.mkv")
        try fm.createSymbolicLink(at: media.appendingPathComponent("link.mkv"), withDestinationURL: other)
        try fm.createSymbolicLink(at: media.appendingPathComponent("linked"), withDestinationURL: outside)
        let externalNFO = outside.appendingPathComponent("outside.nfo")
        try Data("<movie><title>Untrusted</title></movie>".utf8).write(to: externalNFO)
        try fm.createSymbolicLink(at: file.deletingPathExtension().appendingPathExtension("nfo"), withDestinationURL: externalNFO)
        let volumes = Volumes()
        volumes.set([CinemaVolume(uuid: "fixture", name: "Test", root: root)])
        let resolver = CinemaVolumeResolver(probe: volumes)
        let scanner = CinemaScanner(volumeResolver: resolver)
        let folderSource = CinemaSource(kind: .localFolder, name: "Local", path: media.path)
        let db = try SQLiteDatabase(path: ":memory:")
        defer { db.close() }
        let store = try CinemaStore(database: db, volumeResolver: resolver)
        for source in [folderSource, try resolver.source(for: media)] {
            try store.upsertSource(source)
            let progress = ProgressSamples()
            let rows = try await scanner.scan(source) { await progress.record($0) }.entries
            let samples = await progress.values
            #expect(samples == [CinemaScanProgress(foldersScanned: 1, videosFound: 0),
                                CinemaScanProgress(foldersScanned: 2, videosFound: 1)])
            #expect(rows.map(\.relativePath) == ["Story/Voyage.2019.mkv"])
            let entry = try #require(rows.first)
            #expect(entry.title != "Untrusted")
            try store.commit(CinemaScanResult(entries: rows, missedPaths: []), for: source)
            var changed = entry
            changed.title = "Incomplete replacement"
            #expect(throws: CinemaError.invalidEntry) { try store.commit(CinemaScanResult(entries: [changed, changed], missedPaths: []), for: source) }
            #expect(try store.loadCatalog(persistHistory: true).entries.first?.title == entry.title)
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await scanner.scan(source)
            }
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
            let limited = CinemaScanner(volumeResolver: resolver, maxEntries: 1)
            await #expect(throws: CinemaError.scanLimitExceeded) { _ = try await limited.scan(source) }
            #expect(try store.loadCatalog(persistHistory: true).entries.map(\.id) == [entry.id])
            try store.exclude(entryID: entry.id)
            try store.commit(try await scanner.scan(source), for: source)
            let hidden = try store.loadCatalog(persistHistory: true)
            #expect(CinemaCatalogBuilder.build(hidden).allTitles.isEmpty)
            try store.restore(entryID: entry.id)
            let visible = try store.loadCatalog(persistHistory: true)
            #expect(CinemaCatalogBuilder.build(visible).allTitles.count == 1)
            try store.removeSource(id: source.id)
            #expect(try Data(contentsOf: file) == marker)
            #expect(try Data(contentsOf: other) == marker)
        }
    }

    // MARK: Passive drive adapters (no real provider, keychain access, or helper)

    private actor ListingMeter {
        private var active = 0, peak = 0, passive = 0, forbidden = 0
        func recordListing() async {
            passive += 1
            active += 1
            peak = max(active, peak)
            // Give another scan a chance to enter while this method is suspended.
            await Task.yield()
            active -= 1
        }
        func recordForbiddenAction() { forbidden += 1 }
        func summary() -> (passive: Int, peak: Int, forbidden: Int) { (passive, peak, forbidden) }
    }

    private struct FixtureDrive: RemoteDriveProvider {
        enum Mode { case normal, empty, disconnected }
        let id: String
        let rootFolder: RemoteDriveFolder
        let mode: Mode
        let meter = ListingMeter()
        var displayName: String { id }

        func ownership(of url: URL) -> Int? {
            url.scheme == rootFolder.url.scheme && url.host == rootFolder.url.host ? 1 : nil
        }

        func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
            await meter.recordForbiddenAction()
            throw CinemaError.invalidSource
        }
        func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
            await meter.recordForbiddenAction()
            throw CinemaError.invalidEntry
        }
        func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
            await meter.recordForbiddenAction()
            throw CinemaError.invalidEntry
        }

        func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
            await meter.recordListing()
            if mode == .disconnected { return nil }
            if mode == .empty { return [] }
            func row(_ name: String, kind: NetworkShareEntry.Kind) -> NetworkShareEntry {
                let address: URL
                let itemID = "item-" + name
                if let service = CloudService.allCases.first(where: { $0.urlScheme == folder.url.scheme }),
                   let account = folder.url.host {
                    address = CloudDriveAddress(service: service, accountKey: account).url(itemID: itemID, name: name)
                } else {
                    address = folder.url.appendingPathComponent(name, isDirectory: kind == .folder)
                }
                return NetworkShareEntry(url: address, name: name, kind: kind, size: nil, modified: nil, itemID: itemID)
            }
            if folder.url == rootFolder.url {
                return [row("Picked.2020.mkv", kind: .media), row("Sub", kind: .folder),
                        row("More", kind: .folder), row("Caption.srt", kind: .subtitle)]
            }
            return [row(folder.url.lastPathComponent + ".2021.mp4", kind: .media)]
        }
    }

    private func fixture(_ source: CinemaSource, mode: FixtureDrive.Mode = .normal) throws -> (CinemaScanner, FixtureDrive) {
        let root = try #require(URL(string: source.path))
        let id = try #require(source.shareID)
        let provider = FixtureDrive(id: id, rootFolder: RemoteDriveFolder(url: root), mode: mode)
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: source.kind == .quarkFS ? .quarkFS : .webDAV)
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: Volumes()),
                                    remoteListing: CinemaLiveRemoteListing(registry: registry))
        return (scanner, provider)
    }

    @Test func webDAVDateParsingMatchesHTTPAndISOVariantsAcrossConcurrentDocuments() async throws {
        let base = Date(timeIntervalSince1970: 784_111_777)
        let cases: [(String, Date?)] = [
            ("Sun, 06 Nov 1994 08:49:37 GMT", base),
            ("Sunday, 06-Nov-94 08:49:37 GMT", base),
            ("Sun Nov  6 08:49:37 1994", base),
            ("1994-11-06T08:49:37Z", base),
            ("1994-11-06T09:49:37.125+01:00", base.addingTimeInterval(0.125)),
            ("not-a-date", nil)
        ]
        let responses = cases.enumerated().map { index, pair in
            """
            <response><href>/f\(index)</href><propstat><prop><getlastmodified>\(pair.0)</getlastmodified></prop>
            <status>HTTP/1.1 200 OK</status></propstat></response>
            """
        }.joined()
        let document = Data("<multistatus xmlns=\"DAV:\">\(responses)</multistatus>".utf8)
        let expected = cases.map { $0.1 }
        for _ in 0..<2 {
            await withTaskGroup(of: [Date?]?.self) { group in
                for _ in 0..<8 {
                    group.addTask { WebDAVMultistatus.parse(document)?.map(\.modified) }
                }
                for await dates in group { #expect(dates == expected) }
            }
        }
    }

    private actor ProgressSamples {
        private(set) var values: [CinemaScanProgress] = []
        func record(_ value: CinemaScanProgress) { values.append(value) }
    }

    @Test func passiveScansSerialQuarkOneDriveNestedGooglePickedOnly() async throws {
        for kind in [CinemaSourceKind.webDAV, .quarkFS, .oneDrive, .googleDrive] {
            let source = remoteSource(kind)
            let (scanner, provider) = try fixture(source)
            let entries: [CinemaEntry]
            let progress = ProgressSamples()
            let capture: CinemaScanner.ProgressHandler = { await progress.record($0) }
            if kind == .quarkFS {
                async let one = scanner.scan(source, onProgress: capture)
                async let two = scanner.scan(source)
                let (left, right) = try await (one, two)
                #expect(left.entries.map(\.id) == right.entries.map(\.id))
                entries = left.entries
            } else {
                entries = try await scanner.scan(source, onProgress: capture).entries
            }
            let events = await progress.values
            #expect(events.first == CinemaScanProgress(foldersScanned: 1, videosFound: 1))
            #expect(events.last == CinemaScanProgress(foldersScanned: kind == .googleDrive ? 1 : 3, videosFound: entries.count))
            let counts = await provider.meter.summary()
            #expect(counts.peak == 1 && counts.forbidden == 0)
            if kind == .googleDrive {
                #expect(counts.passive == 1 && entries.map(\.relativePath) == ["Picked.2020.mkv"])
            } else {
                #expect(counts.passive == (kind == .quarkFS ? 6 : 3))
                #expect(Set(entries.map(\.relativePath)) == ["Picked.2020.mkv", "Sub/Sub.2021.mp4", "More/More.2021.mp4"])
            }
            let db = try SQLiteDatabase(path: ":memory:")
            defer { db.close() }
            let store = try CinemaStore(database: db, volumeResolver: CinemaVolumeResolver(probe: Volumes()))
            try store.upsertSource(source)
            try store.commit(CinemaScanResult(entries: entries, missedPaths: []), for: source)
            let (empty, _) = try fixture(source, mode: .empty)
            let blank = try await empty.scan(source)
            #expect(throws: CinemaError.emptyScan) { try store.commit(blank, for: source) }
            let (offline, disconnected) = try fixture(source, mode: .disconnected)
            await #expect(throws: CinemaScanListingError(reason: .other)) { _ = try await offline.scan(source) }
            let failed = await disconnected.meter.summary()
            #expect(failed.passive == 1 && failed.forbidden == 0)
            let saved = try store.loadCatalog(persistHistory: true)
            #expect(Set(saved.entries.map(\.id)) == Set(entries.map(\.id)))
        }
    }

    @Test func nfoGenreIsConfinedToApprovedSidecarsAndDoctypeIsRejected() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let selected = try directory(root, "Films")
        let film = try video(selected, "River.2021.mkv")
        let sidecar = film.deletingPathExtension().appendingPathExtension("nfo")
        try Data("<movie><title>River</title><genre>Documentary</genre></movie>".utf8).write(to: sidecar)
        let scanner = CinemaScanner(volumeResolver: CinemaVolumeResolver(probe: Volumes()))
        let source = CinemaSource(kind: .localFolder, name: "Local", path: selected.path)
        let scanned = try await scanner.scan(source).entries
        let item = try #require(scanned.first)
        #expect(CinemaCategorizer.category(for: item) == .documentary)

        let external = root.appendingPathComponent("external.txt")
        try Data("OutsideMarker".utf8).write(to: external)
        let xml = """
            <!DOCTYPE movie [<!ENTITY test SYSTEM "\(external.absoluteString)">]>
            <movie><title>&test;</title><genre>Documentary</genre></movie>
            """
        try Data(xml.utf8).write(to: sidecar)
        let rejected = try await scanner.scan(source).entries
        let safe = try #require(rejected.first)
        #expect(safe.title != "OutsideMarker" && safe.genres.isEmpty)
    }

    @Test func volumeUUIDRebindsAfterRenameWithoutDroppingPosterHistoryPinOrExclusion() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let volume = try directory(root, "Original")
        let folder = try directory(volume, "Movies")
        let film = try video(folder, "Harbor.2018.mkv")
        try video(folder, "Hidden.2017.mkv")
        let volumes = Volumes()
        let uuid = UUID().uuidString
        volumes.set([CinemaVolume(uuid: uuid, name: "Original", root: volume)])
        let resolver = CinemaVolumeResolver(probe: volumes)
        let source = try resolver.source(for: folder)
        #expect(source.volumeUUID == uuid && source.relativePathOnVolume == "Movies")
        let scanner = CinemaScanner(volumeResolver: resolver)
        let lib = library(root)
        defer { lib.close() }
        let db = try #require(lib.database)
        _ = try #require(lib.artworkStore)
        let store = try CinemaStore(database: db, volumeResolver: resolver, artworkDirectories: lib.artworkDirectories)
        try store.upsertSource(source)
        let entries = try await scanner.scan(source).entries
        let visible = try #require(entries.first { $0.relativePath == film.lastPathComponent })
        let excluded = try #require(entries.first { $0.id != visible.id })
        let key = try #require(visible.identityKey)
        try store.commit(CinemaScanResult(entries: entries, missedPaths: []), for: source)
        try store.exclude(entryID: excluded.id)
        try db.run("""
            INSERT INTO media(path,title,duration,resume_position,last_played,height,audio_codec)
            VALUES(?, 'Harbor', 160, 40, 1700000000, 720, 'aac')
            """, [.text(film.path)])
        let poster = lib.artworkDirectories.userImages.appendingPathComponent("owned.jpg")
        try fm.createDirectory(at: lib.artworkDirectories.userImages, withIntermediateDirectories: true)
        try marker.write(to: poster)
        try db.run("""
            INSERT INTO artwork(title_key,source,provider,provider_id,file,file_size,width,height,source_stamp,
                                fetched_at,expires_at,attempts,user_locked,last_used_at,content_media,content_genres)
            VALUES(?, 'user', '', '', 'owned.jpg', 12, 10, 10, '', 1, NULL, 0, 1, 1, 'movie', '16')
            """, [.text(key)])
        func snapshot() throws -> CinemaHomeSnapshot {
            CinemaCatalogBuilder.build(try store.loadCatalog(persistHistory: true))
        }
        let before = try #require(try snapshot().allTitles.first)
        #expect(before.watchProgress == 0.25 && before.posterURL == poster && before.category == .anime)
        #expect(before.badges == ["720p", "AAC"])
        try store.setPreference(CinemaTitlePreference(titleID: before.id, isPinned: true, tags: ["Later"]))

        // A normal unplug retains history, but no playback URL survives.
        volumes.set([])
        let offline = try snapshot()
        let unavailable = try #require(offline.allTitles.first)
        #expect(unavailable.availability == .offlineVolume(volumeName: "Original"))
        #expect(unavailable.watchProgress == 0.25 && unavailable.posterURL == poster && unavailable.isPinned)
        #expect(unavailable.asHomeTitle() == nil && offline.continueWatching.isEmpty)
        #expect(throws: CinemaError.offlineVolume(volumeName: "Original")) { _ = try resolver.resolve(visible, in: source) }
        #expect(throws: CinemaError.emptyScan) { try store.commit(CinemaScanResult(entries: [], missedPaths: []), for: source) }
        #expect(try snapshot().allTitles.count == 1)

        // A different UUID at the original mount must not supply a playback URL
        // or a path-only history match, even when the filename is identical.
        volumes.set([CinemaVolume(uuid: UUID().uuidString, name: "Original", root: volume)])
        let contested = try #require(try snapshot().allTitles.first)
        #expect(contested.availability == .offlineVolume(volumeName: "Original"))
        #expect(contested.watchProgress == nil && contested.lastPlayedAt == nil && contested.asHomeTitle() == nil)

        let renamed = root.appendingPathComponent("Renamed", isDirectory: true)
        try fm.moveItem(at: volume, to: renamed)
        volumes.set([CinemaVolume(uuid: uuid, name: "Renamed", root: renamed)])
        let newFolder = renamed.appendingPathComponent("Movies", isDirectory: true)
        #expect(try resolver.source(for: newFolder).id == source.id)
        // The new path may already have a metadata-only library row. It must not
        // erase a genuine play position retained under the verified old path.
        try db.run("INSERT INTO media(path,title) VALUES(?, 'Harbor')",
                   [.text(newFolder.appendingPathComponent(film.lastPathComponent).path)])
        let rescanned = try await scanner.scan(source).entries
        #expect(Set(rescanned.map(\.id)) == Set(entries.map(\.id)))
        try store.commit(CinemaScanResult(entries: rescanned, missedPaths: []), for: source)
        let rebound = try snapshot()
        #expect(rebound.allTitles.count == 1)
        let current = try #require(rebound.continueWatching.first)
        #expect(current.id == before.id && current.isPinned && current.tags == ["Later"])
        #expect(current.watchProgress == 0.25 && current.posterURL == poster)
        let target = try resolver.resolve(visible, in: source)
        #expect(target == newFolder.appendingPathComponent(film.lastPathComponent))
        #expect(current.asHomeTitle()?.resumeItem.url == target)
        #expect(try Data(contentsOf: target) == marker)
        try store.restore(entryID: excluded.id)
        #expect(try snapshot().allTitles.count == 2)
    }

    @Test func historyIsReadLiveAndCanBeDisabledOrClearedWithoutLosingCuration() async throws {
        let root = try scratch()
        defer { try? fm.removeItem(at: root) }
        let folder = try directory(root, "Selected")
        let file = try video(folder, "Visible.2020.mkv")
        let source = CinemaSource(kind: .localFolder, name: "Selected", path: folder.path)
        let lib = library(root)
        defer { lib.close() }
        let db = try #require(lib.database)
        let resolver = CinemaVolumeResolver(probe: Volumes())
        let store = try CinemaStore(database: db, volumeResolver: resolver)
        try store.upsertSource(source)
        let scans = try await CinemaScanner(volumeResolver: resolver).scan(source).entries
        try store.commit(CinemaScanResult(entries: scans, missedPaths: []), for: source)
        try store.addManualEntry(creatorEntry())
        try store.addManualEntry(.vod(CinemaVODSnapshot(titleKey: "fixture", title: "Action", typeName: "电影")))
        try db.run("""
            INSERT INTO media(path,title,duration,resume_position,last_played,play_count)
            VALUES(?, 'Visible', 120, 30, 1700000000, 1)
            """, [.text(file.path)])
        let mediaID = db.lastInsertRowID
        try db.run("INSERT INTO favorites(media_id) VALUES(?)", [.integer(mediaID)])
        let shown = CinemaCatalogBuilder.build(try store.loadCatalog(persistHistory: true))
        let tile = try #require(shown.continueWatching.first)
        #expect(tile.isFavorite && tile.watchProgress == 0.25)
        let home = try #require(tile.asHomeTitle())
        #expect(home.resumeItem.id == mediaID && home.resumeStartTime == 30)
        try db.run("UPDATE media SET resume_position=60 WHERE id=?", [.integer(mediaID)])
        let updated = CinemaCatalogBuilder.build(try store.loadCatalog(persistHistory: true))
        #expect(updated.continueWatching.first?.watchProgress == 0.5)

        let hidden = try store.loadCatalog(persistHistory: false)
        #expect(hidden.entries.allSatisfy { $0.watchProgress == nil && $0.lastPlayedAt == nil && $0.resumePosition == 0 })
        #expect(CinemaCatalogBuilder.build(hidden).continueWatching.isEmpty)
        #expect(try db.scalarInt("SELECT resume_position FROM media WHERE id=?", [.integer(mediaID)]) == 60)

        #expect(lib.clearHistory().didCommit)
        let cleared = try store.loadCatalog(persistHistory: true)
        #expect(cleared.sources.map(\.id) == [source.id] && cleared.entries.count == 3)
        #expect(cleared.entries.contains { $0.vod != nil } && cleared.entries.contains { $0.creator != nil })
        #expect(cleared.entries.allSatisfy { $0.lastPlayedAt == nil && $0.watchProgress == nil && !$0.watched })
        #expect(CinemaCatalogBuilder.build(cleared).continueWatching.isEmpty)
        #expect(try Data(contentsOf: file) == marker)
    }
}
