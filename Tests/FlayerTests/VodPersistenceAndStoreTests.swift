import Foundation
import os
import Testing
@testable import Flayer

@MainActor
@Suite("VOD migration, privacy, provider, and store façade")
struct VodPersistenceAndStoreTests {
    /// Builds a 0.6.2-era database (schema version 3, with `media_placement` and `media_track_counts`,
    /// but WITHOUT `vod_item`).
    private func make062Database(at url: URL) throws -> [String: [[String: SQLiteValue]]] {
        let db = try SQLiteDatabase(path: url.path)
        try db.execute(MediaLibrary.baseSchema)
        try db.execute(MediaLibrary.v2Schema)
        try db.execute(ArtworkSchema.statements)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS media_track_counts (
                media_id INTEGER PRIMARY KEY REFERENCES media(id) ON DELETE CASCADE,
                audio_count INTEGER,
                subtitle_count INTEGER
            );
            """)
        try db.execute(MediaLibrary.mediaPlacementSchema)
        db.userVersion = 3
        let now = 1_700_000_000.0
        try db.run("""
            INSERT INTO media (id, path, title, kind, container, duration, date_added, last_played, play_count, resume_position, watched)
            VALUES (1, '/media/雾港的回声 (2019).mkv', '雾港的回声 (2019)', 'file', 'mkv', 5400, ?, ?, 2, 600, 0)
            """, [.real(now), .real(now + 100)])
        try db.run("INSERT INTO history (id, media_id, path, title, played_at, position) VALUES (1, 1, '/media/雾港的回声 (2019).mkv', '雾港的回声 (2019)', ?, 600)", [.real(now + 100)])
        try db.run("INSERT INTO media_placement (path, role, series_key, tmdb_ref, updated_at) VALUES ('/media/雾港的回声 (2019).mkv', 'film', NULL, '42', ?)", [.real(now)])
        var snapshot: [String: [[String: SQLiteValue]]] = [:]
        for table in ["media", "history", "media_placement"] {
            snapshot[table] = try db.query("SELECT * FROM \(table) ORDER BY 1")
        }
        db.close()
        return snapshot
    }

    @Test func migrationFrom062AddsVodItemTableKeepsVersionThreeAndSupportsReverseReads() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-migrate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dbURL = folder.appendingPathComponent("library.sqlite")
        let before = try make062Database(at: dbURL)

        // Precondition: 0.6.2 DB has no `vod_item`, and the read-only VodItemStore handles the missing table gracefully.
        let legacyReader = VodItemStore(databaseURL: dbURL, readOnly: true)
        #expect(legacyReader.record(forPath: "flayer-vod://title/abcdef012345/1/media/test") == nil)
        #expect(legacyReader.persistedRecords().isEmpty)
        legacyReader.close()

        // Open with current MediaLibrary: gets `vod_item`, old rows intact, schemaVersion stays 3.
        let library = MediaLibrary(databaseURL: dbURL)
        let db = try #require(library.database)
        #expect(MediaLibrary.schemaVersion == 3 && db.userVersion == 3)
        #expect(library.lastError == nil)
        #expect(db.tableExists(VodItemStore.tableName))
        for col in ["path", "title_key", "title", "year", "source_id", "vod_id", "line", "episode", "episode_label", "poster_url", "updated_at"] {
            #expect(db.columnExists(col, in: VodItemStore.tableName), "Missing column \(col)")
        }
        for (table, expectedRows) in before {
            let afterRows = try db.query("SELECT * FROM \(table) ORDER BY 1")
            #expect(afterRows == expectedRows, "\(table) changed during migration")
        }

        // Write a vod_item row (verifying credentialed poster URLs are stripped before insert while clean ones persist).
        let itemStore = VodItemStore(databaseURL: dbURL)
        let sourceID = UUID()
        let stable = try #require(VodIdentity.stableSource(title: "时轨之门", year: 2024, episodeNumber: 3, isFilm: false))
        let recordWithSecretPoster = VodItemRecord(
            path: stable.url.absoluteString,
            titleKey: VodIdentity.titleKey(title: "时轨之门", year: 2024),
            title: "时轨之门",
            year: 2024,
            sourceID: sourceID,
            vodID: "88",
            line: "hls_m3u8",
            episode: 3,
            episodeLabel: "第03集",
            posterURL: URL(string: "https://poster.example.invalid/88.jpg?token=secret123")
        )
        try itemStore.save(recordWithSecretPoster, persistHistory: true)
        #expect(itemStore.record(forPath: stable.url.absoluteString)?.posterURL == nil)

        var cleanRecord = recordWithSecretPoster
        cleanRecord.posterURL = URL(string: "https://poster.example.invalid/88.jpg")
        try itemStore.save(cleanRecord, persistHistory: true)
        itemStore.close()
        library.close()

        // Rule 6 forward + reverse compatibility: reopening is idempotent, `userVersion == 3`, and 0.6.2-era queries
        // (`item(for:)`, `recentItems`, `HomeLibraryReader`) still read legacy rows cleanly after `vod_item` writes.
        let reopened = MediaLibrary(databaseURL: dbURL)
        defer { reopened.close() }
        #expect(try #require(reopened.database).userVersion == 3 && reopened.lastError == nil)
        let legacyURL = URL(fileURLWithPath: "/media/雾港的回声 (2019).mkv")
        #expect(reopened.item(for: legacyURL)?.resumePosition == 600)
        #expect(reopened.recentItems.contains { $0.url == legacyURL })
        let homeReader = HomeLibraryReader(databaseURL: dbURL)
        defer { homeReader.close() }
        #expect(homeReader.rows().contains { $0.url == legacyURL })

        let checkStore = VodItemStore(databaseURL: dbURL, readOnly: true)
        defer { checkStore.close() }
        let readBack = try #require(checkStore.record(forPath: stable.url.absoluteString))
        #expect(readBack.sourceID == sourceID && readBack.vodID == "88" && readBack.line == "hls_m3u8" && readBack.episode == 3)
        #expect(readBack.posterURL?.absoluteString == "https://poster.example.invalid/88.jpg")
    }

    @Test func historyOffWritesNothingToSQLiteAndClearRemoveOrDeleteCleansVodItemsAndBumpsCache() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-privacy-history")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dbURL = folder.appendingPathComponent("library.sqlite")
        let prefsURL = folder.appendingPathComponent("preferences.json")

        let secretStreamURL = "https://cdn-secret.example.invalid/signed/ep1.m3u8?token=supersecret999"
        let server = try LoopbackHTTPServer { request in
            if request.query["ac"] == "detail" {
                return .json([
                    "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                    "list": [[
                        "vod_id": "55",
                        "vod_name": "星环战记",
                        "vod_year": "2023",
                        "vod_play_from": "line_a$$$line_b",
                        "vod_play_url": "第01集$\(secretStreamURL)#第02集$https://cdn-secret.example.invalid/signed/ep2.m3u8?token=ep2secret#第03集$https://cdn-secret.example.invalid/signed/ep3.m3u8?token=ep3secret$$$第01集$https://cdn-secret.example.invalid/alt/ep1.m3u8#第02集$https://cdn-secret.example.invalid/alt/ep2.m3u8#第03集$https://cdn-secret.example.invalid/alt/ep3.m3u8",
                    ]],
                ])
            }
            return .notFound
        }
        let base = try await server.start()
        defer { server.stop() }

        let prefs = FlayerPreferencesStore(fileURL: prefsURL)
        prefs.value.vodEnabled = true
        prefs.value.persistHistory = false
        let source = VodSource(name: "示例源 A", baseURL: base)
        prefs.value.vodSources = [source]

        let registry = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: dbURL, drives: registry)
        defer { library.close() }

        let store = VodStore(preferences: { prefs }, library: library, client: VodCMSClient(timeout: 5))
        defer { store.itemStore.close() }
        store.register(in: registry)

        let title = VodTitle(
            id: "m:star|s0|2023",
            titleKey: VodIdentity.titleKey(title: "星环战记", year: 2023),
            title: "星环战记",
            year: 2023,
            offers: [VodOffer(
                source: source,
                vodID: "55",
                title: "星环战记",
                year: 2023,
                lines: [
                    VodPlayLine(index: 0, name: "line_a", episodes: [
                        VodEpisode(number: 1, label: "第01集", streamURL: URL(string: secretStreamURL)!),
                        VodEpisode(number: 2, label: "第02集", streamURL: URL(string: "https://cdn-secret.example.invalid/signed/ep2.m3u8?token=ep2secret")!),
                        VodEpisode(number: 3, label: "第03集", streamURL: URL(string: "https://cdn-secret.example.invalid/signed/ep3.m3u8?token=ep3secret")!),
                    ]),
                    VodPlayLine(index: 1, name: "line_b", episodes: [
                        VodEpisode(number: 1, label: "第01集", streamURL: URL(string: "https://cdn-secret.example.invalid/alt/ep1.m3u8")!),
                        VodEpisode(number: 2, label: "第02集", streamURL: URL(string: "https://cdn-secret.example.invalid/alt/ep2.m3u8")!),
                        VodEpisode(number: 3, label: "第03集", streamURL: URL(string: "https://cdn-secret.example.invalid/alt/ep3.m3u8")!),
                    ]),
                ],
                detailLoaded: true
            )]
        )

        // 1. With history OFF: playbackSource uses in-memory session map only, writes NO vod_item and NO media rows.
        let stableEp1 = try #require(store.playbackSource(for: title, episode: 1))
        let db = try #require(library.database)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM vod_item") == 0, "History off must write zero vod_item rows")
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 0, "History off must write zero media rows")
        #expect(store.itemStore.sessionCount == 1)

        // Provider still resolves from the session map while history is off.
        let resolvedOff = try await registry.resolve(stableEp1)
        #expect(resolvedOff.url.absoluteString == secretStreamURL)

        // Switching line via playbackSource bumps DriveResolutionCache revision (#6).
        let revBeforePlaybackLineChange = registry.resolutionCacheRevision
        let lineBSel = VodLineSelection(sourceID: source.id, vodID: "55", lineName: "line_b", lineIndex: 1)
        _ = store.playbackSource(for: title, episode: 1, line: lineBSel)
        #expect(registry.resolutionCacheRevision != revBeforePlaybackLineChange)

        // 2. Turn history ON: playbackSource writes vod_item; simulated open writes media + history.
        prefs.value.persistHistory = true
        let stableEp1On = try #require(store.playbackSource(for: title, episode: 1))
        let stableEp2On = try #require(store.playbackSource(for: title, episode: 2))
        let stableEp3On = try #require(store.playbackSource(for: title, episode: 3))
        for (src, pos) in [(stableEp1On, 120.0), (stableEp2On, 45.0), (stableEp3On, 30.0)] {
            let resume = try #require(MediaPersistence.resumeSource(src))
            library.notePlaybackOpened(source: src, resumeSource: resume)
            library.saveResumePosition(source: resume, seconds: pos, duration: 2400)
        }

        #expect(try db.scalarInt("SELECT COUNT(*) FROM vod_item") == 3)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 3)

        // 3. Assert NO stream URL, playlist URL, or segment token exists ANYWHERE in SQLite or preferences.json.
        for table in ["media", "history", "vod_item", "settings"] {
            let rows = try db.query("SELECT * FROM \(table)")
            let dumped = rows.description
            #expect(!dumped.contains("cdn-secret.example.invalid"), "Stream host leaked into \(table)")
            #expect(!dumped.contains("supersecret999"), "Stream token leaked into \(table)")
            #expect(!dumped.contains(".m3u8"), "Playlist URL leaked into \(table)")
            #expect(!dumped.contains(".ts"), "Segment URL leaked into \(table)")
        }
        let prefsText = try String(contentsOf: prefsURL, encoding: .utf8)
        #expect(!prefsText.contains("cdn-secret.example.invalid") && !prefsText.contains("supersecret999") && !prefsText.contains(".m3u8"))

        // 4. MediaLibrary.deleteItem removes matching vod_item row and bumps DriveResolutionCache.
        let revBeforeDelete = registry.resolutionCacheRevision
        library.deleteItem(url: stableEp3On.url)
        #expect(store.itemStore.record(forPath: stableEp3On.url.absoluteString) == nil)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM vod_item") == 2)
        #expect(registry.resolutionCacheRevision != revBeforeDelete)

        // 5. Remove-from-recents (whole series or single episode) removes matching vod_item rows and bumps revision.
        let ep1MediaID = try #require(library.item(for: stableEp1On.url)?.id)
        let revBeforeRemove = registry.resolutionCacheRevision
        library.removeFromRecent(mediaIDs: [ep1MediaID])
        #expect(store.itemStore.record(forPath: stableEp1On.url.absoluteString) == nil)
        #expect(store.itemStore.record(forPath: stableEp2On.url.absoluteString) != nil)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM vod_item") == 1)
        #expect(registry.resolutionCacheRevision != revBeforeRemove)

        // 6. Clear-history removes all remaining vod_item rows, session map entries, and bumps DriveResolutionCache.
        prefs.value.persistHistory = false
        _ = store.playbackSource(for: title, episode: 1) // adds back to session map
        #expect(store.itemStore.sessionCount == 1)
        let revBeforeClear = registry.resolutionCacheRevision
        library.clearHistory()
        #expect(try db.scalarInt("SELECT COUNT(*) FROM vod_item") == 0)
        #expect(store.itemStore.sessionCount == 0)
        #expect(registry.resolutionCacheRevision != revBeforeClear)
    }

    @Test func itemStoreWriteFailurePreservesSessionMapAndPlaybackFallsBack() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-write-fail")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Non-existent parent directory guarantees SQLite open fails on write.
        let unwritableDB = folder.appendingPathComponent("missing-dir/sub/library.sqlite")
        let itemStore = VodItemStore(databaseURL: unwritableDB)
        defer { itemStore.close() }

        let sourceID = UUID()
        let stable = try #require(VodIdentity.stableSource(title: "晴空物语", year: 2022, episodeNumber: nil, isFilm: true))
        let existing = VodItemRecord(
            path: stable.url.absoluteString,
            titleKey: VodIdentity.titleKey(title: "晴空物语", year: 2022),
            title: "晴空物语",
            year: 2022,
            sourceID: sourceID,
            vodID: "1",
            line: "line_a",
            episode: 0,
            episodeLabel: "正片"
        )
        try itemStore.save(existing, persistHistory: false)
        #expect(itemStore.record(forPath: stable.url.absoluteString)?.line == "line_a")

        // Attempting durable save against unwritable path must throw AND preserve the existing sessionMap entry (#31).
        var updated = existing
        updated.line = "line_b"
        #expect(throws: Error.self) {
            try itemStore.save(updated, persistHistory: true)
        }
        #expect(itemStore.record(forPath: stable.url.absoluteString)?.line == "line_a")

        // Test the enabled VOD route: master-off must not create even a transient item mapping.
        // Durable write failure must still transparently fall back to sessionMap when active.
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = true
        prefs.value.persistHistory = true
        let source = try VodSource(id: sourceID, name: "示例源 A", address: "https://a.example.invalid")
        prefs.value.vodSources = [source]
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("ok.sqlite"))
        defer { library.close() }
        let store = VodStore(preferences: { prefs }, library: library, itemStore: itemStore)
        let title = VodTitle(
            id: "m:sky|s0|2022", titleKey: existing.titleKey, title: "晴空物语", year: 2022,
            offers: [VodOffer(
                source: source, vodID: "1", title: "晴空物语", year: 2022,
                lines: [VodPlayLine(index: 0, name: "line_b", episodes: [
                    VodEpisode(number: 1, label: "正片", streamURL: URL(string: "https://cdn.example.invalid/sky.m3u8")!),
                ])],
                detailLoaded: true
            )]
        )
        let prepared = try #require(store.playbackSource(for: title))
        #expect(store.storedItem(for: prepared.url)?.line == "line_b")
    }

    @Test func providerOwnershipFreshResolveRefererPolicyMismatchedIDAndErrors() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-provider")
        defer { try? FileManager.default.removeItem(at: folder) }
        let itemStore = VodItemStore(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { itemStore.close() }

        let versionCounter = OSAllocatedUnfairLock(initialState: 0)
        let server = try LoopbackHTTPServer { request in
            guard request.query["ac"] == "detail" else { return .notFound }
            if request.query["ids"] == "mismatch" {
                // Server ignores `ids` and returns an unrelated vod_id -> must throw sourceUnavailableError (#30).
                return .json([
                    "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                    "list": [[
                        "vod_id": "999",
                        "vod_name": "无关影片",
                        "vod_play_from": "lineA",
                        "vod_play_url": "正片$https://cdn-other.example.invalid/wrong.m3u8",
                    ]],
                ])
            }
            guard request.query["ids"] == "77" else { return .notFound }
            let n = versionCounter.withLock { v -> Int in v += 1; return v }
            let host = request.header("host") ?? "127.0.0.1"
            return .json([
                "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                "list": [[
                    "vod_id": "77",
                    "vod_name": "雾港的回声",
                    "vod_year": "2019",
                    "vod_play_from": "lineA$$$lineB$$$lineWrongPort",
                    "vod_play_url": [
                        "正片$https://cdn-other.example.invalid/v\(n)/movie.m3u8",
                        "正片$http://\(host)/same-host/v\(n)/movie.m3u8",
                        "正片$http://127.0.0.1:8686/other-port/v\(n)/movie.m3u8",
                    ].joined(separator: "$$$"),
                ]],
            ])
        }
        let base = try await server.start()
        defer { server.stop() }

        let source = VodSource(name: "示例源 A", baseURL: base)
        let activeSources = OSAllocatedUnfairLock(initialState: [source])
        let provider = VodDriveProvider(
            itemStore: itemStore,
            sources: { activeSources.withLock { $0 } },
            client: VodCMSClient(timeout: 5)
        )

        #expect(provider.availability == .hidden)
        #expect(try await provider.list(provider.rootFolder).isEmpty)

        // Direct Referer policy checks (#7): no HTTPS->HTTP downgrade, no port mismatch, origin-only (no subpath).
        let httpsWithSubpath = URL(string: "https://source.example.invalid/private/sub")!
        #expect(VodDriveProvider.originReferer(for: httpsWithSubpath) == "https://source.example.invalid/")
        #expect(VodDriveProvider.shouldAttachReferer(
            streamURL: URL(string: "https://source.example.invalid/v.m3u8")!,
            sourceBaseURL: httpsWithSubpath
        ) == true)
        #expect(VodDriveProvider.shouldAttachReferer(
            streamURL: URL(string: "https://cdn.source.example.invalid/v.m3u8")!,
            sourceBaseURL: httpsWithSubpath
        ) == true)
        #expect(VodDriveProvider.shouldAttachReferer(
            streamURL: URL(string: "http://source.example.invalid/v.m3u8")!,
            sourceBaseURL: httpsWithSubpath
        ) == false, "Must never downgrade HTTPS Referer over HTTP")
        #expect(VodDriveProvider.shouldAttachReferer(
            streamURL: URL(string: "http://cdn.source.example.invalid/v.m3u8")!,
            sourceBaseURL: httpsWithSubpath
        ) == false, "Must never downgrade HTTPS Referer over HTTP subdomain")
        #expect(VodDriveProvider.shouldAttachReferer(
            streamURL: URL(string: "http://127.0.0.1:8686/v.m3u8")!,
            sourceBaseURL: URL(string: "http://127.0.0.1:9000")!
        ) == false, "Must not attach Referer across different ports on same host")

        let stable = try #require(VodIdentity.stableSource(title: "雾港的回声", year: 2019, episodeNumber: nil, isFilm: true))
        #expect(provider.ownership(of: stable.url) == 0)
        #expect(provider.ownership(of: URL(string: "https://example.invalid/a.m3u8")!) == nil)
        #expect(provider.ownership(of: URL(fileURLWithPath: "/tmp/a.mkv")) == nil)
        #expect(provider.ownership(of: URL(string: "flayer-vod://title/bad?query=1")!) == nil)
        #expect(try await provider.version(of: stable) == nil)

        // MediaPersistence.source keeps stable URL + driveID and drops headers/referer/userAgent.
        var annotated = stable
        annotated.headers = ["X-Custom": "secret"]
        annotated.referer = "https://example.invalid/"
        annotated.userAgent = "CustomUA"
        let persisted = try #require(MediaPersistence.source(annotated))
        #expect(persisted.url == stable.url && persisted.driveID == VodIdentity.driveID)
        #expect(persisted.headers.isEmpty && persisted.referer == nil && persisted.userAgent == nil)

        // Save lineA (third-party CDN host -> no Referer leaked) and resolve twice -> fresh URL each time.
        try itemStore.save(VodItemRecord(
            path: stable.url.absoluteString,
            titleKey: VodIdentity.titleKey(title: "雾港的回声", year: 2019),
            title: "雾港的回声",
            year: 2019,
            sourceID: source.id,
            vodID: "77",
            line: "lineA",
            episode: 0,
            episodeLabel: "正片"
        ), persistHistory: true)

        let first = try await provider.resolve(stable)
        #expect(first.url.absoluteString == "https://cdn-other.example.invalid/v1/movie.m3u8")
        #expect(first.referer == nil, "Must not leak source host as Referer to third-party CDN")

        let second = try await provider.resolve(stable)
        #expect(second.url.absoluteString == "https://cdn-other.example.invalid/v2/movie.m3u8")

        func retargetFixture(_ line: String, id: String = "77") throws {
            var record = try #require(itemStore.record(forPath: stable.url.absoluteString))
            record.line = line
            record.vodID = id
            try itemStore.save(record, persistHistory: true)
        }
        try retargetFixture("lineB")
        let sameOrigin = try await provider.resolve(stable)
        #expect(sameOrigin.url.absoluteString == "\(base.absoluteString)/same-host/v3/movie.m3u8")
        #expect(sameOrigin.referer == base.absoluteString + "/")

        // Switch record to lineWrongPort (same host 127.0.0.1, DIFFERENT port 8686 -> NO Referer attached).
        try retargetFixture("lineWrongPort")
        let wrongPort = try await provider.resolve(stable)
        #expect(wrongPort.referer == nil)

        // Mismatched vod_id in detail response must throw sourceUnavailableError (never fall back to items.first).
        try retargetFixture("lineA", id: "mismatch")
        await #expect(throws: VodDriveProvider.sourceUnavailableError()) {
            _ = try await provider.resolve(stable)
        }

        // Removing the source produces the localized unavailable-source FlayerError without leaking URLs.
        activeSources.withLock { $0 = [] }
        do {
            _ = try await provider.resolve(stable)
            Issue.record("Expected removed-source FlayerError")
        } catch let error as FlayerError {
            #expect(error == VodDriveProvider.sourceUnavailableError())
            #expect(error.category == .network && error.recoveries == [.retry])
            #expect(!error.message.contains("127.0.0.1") && !error.message.contains("cdn-other"))
        }

        // Verify the unavailable-source message is localized in all 9 non-zh-Hans languages.
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                let localized = VodDriveProvider.sourceUnavailableError().message
                #expect(!localized.isEmpty && localized != "这个影视源现在用不了。在“影视”里重新搜索这部片，换一个源试试。", "\(language.rawValue)")
            }
        }
    }

    @Test func vodStoreFacadeManagesSourcesRegistrationSearchDetailAndSwitchLineReopen() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-store")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dbURL = folder.appendingPathComponent("library.sqlite")
        let prefsURL = folder.appendingPathComponent("preferences.json")

        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/api.php/provide/vod/":
                if request.query["ac"] == "videolist" {
                    let pg = request.query["pg"] ?? "1"
                    if request.query["wd"] == nil {
                        return .json(["code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 0, "list": []])
                    }
                    if pg == "1" {
                        return .json([
                            "code": 1, "page": 1, "pagecount": 2, "limit": "20", "total": 2,
                            "list": [[
                                "vod_id": "10",
                                "vod_name": "时轨之门",
                                "vod_year": "2024",
                                "vod_remarks": "全 2 集",
                            ]],
                        ])
                    }
                    return .json([
                        "code": 1, "page": 2, "pagecount": 2, "limit": "20", "total": 2,
                        "list": [[
                            "vod_id": "11",
                            "vod_name": "晴空物语",
                            "vod_year": "2022",
                            "vod_remarks": "HD",
                        ]],
                    ])
                }
                if request.query["ac"] == "detail" {
                    let base = "http://" + (request.header("host") ?? "127.0.0.1")
                    return .json([
                        "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                        "list": [[
                            "vod_id": "10",
                            "vod_name": "时轨之门",
                            "vod_year": "2024",
                            "vod_play_from": "line1$$$line2$$$short_line",
                            "vod_play_url": "第01集$\(base)/l1/1.m3u8#第02集$\(base)/l1/2.m3u8$$$第01集$\(base)/l2/1.m3u8#第02集$\(base)/l2/2.m3u8$$$第01集$\(base)/ls/1.m3u8",
                        ]],
                    ])
                }
                return .notFound
            case "/l1/1.m3u8", "/l2/1.m3u8", "/ls/1.m3u8":
                return .text("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\n/seg.ts\n", type: "application/vnd.apple.mpegurl")
            case "/seg.ts":
                return .init(status: 200, headers: ["Content-Type": "video/mp2t"], body: Data(repeating: 0x47, count: 4096))
            default:
                return .notFound
            }
        }
        let base = try await server.start()
        defer { server.stop() }

        let prefs = FlayerPreferencesStore(fileURL: prefsURL)
        let registry = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: dbURL, drives: registry)
        defer { library.close() }

        var playingURL: URL?
        var playingPos: Double?
        var reopened: [(url: URL, position: Double?)] = []
        let reopenGate = AsyncStream<Void>.makeStream()
        var lastReopenTask: Task<Void, Never>?

        let store = VodStore(
            preferences: { prefs },
            library: library,
            client: VodCMSClient(timeout: 5),
            probe: VodProbe(perLineTimeout: 5, maxSampleBytes: 4096),
            currentPlaybackURL: { playingURL },
            currentPlaybackPosition: { playingPos },
            reopen: { url, position in
                reopened.append((url, position))
                let task = Task { @MainActor in
                    for await _ in reopenGate.stream {}
                }
                lastReopenTask = task
                return task
            }
        )
        defer { store.itemStore.close() }

        // Switch OFF -> registers empty provider list.
        store.register(in: registry)
        #expect(registry.providers.isEmpty)

        // Switch ON -> registers VodDriveProvider under group "vod".
        store.isEnabled = true
        store.register(in: registry)
        #expect(registry.providers.map(\.id) == [VodIdentity.driveID])

        // Source management: add, duplicate refused, rename normalization (#9), reorder, toggle, test, remove.
        let s1 = try store.addSource(address: base.absoluteString, name: "示例源 A", testImmediately: false)
        #expect(throws: FlayerError.self) { _ = try store.addSource(address: base.absoluteString + "/", name: "重复", testImmediately: false) }
        let s2 = try store.addSource(address: "https://b.example.invalid", name: "示例源 B", testImmediately: false)
        store.moveSourceUp(id: s2.id)
        #expect(store.sources.map(\.id) == [s2.id, s1.id])
        store.moveSourceToTop(id: s1.id)
        #expect(store.sources.map(\.id) == [s1.id, s2.id])
        store.renameSource(id: s2.id, name: "改名\n源\tB")
        #expect(store.sources[1].name == "改名 源 B")
        store.setSourceEnabled(false, id: s2.id)
        #expect(store.enabledSources.map(\.id) == [s1.id])

        let testOutcome = await store.testSource(id: s1.id).value
        if case .reachable? = testOutcome {} else { Issue.record("Expected reachable, got \(String(describing: testOutcome))") }

        store.removeSource(id: s2.id)
        #expect(store.sources.map(\.id) == [s1.id])

        // Search -> loadMore -> openDetail (lazy detail + probe).
        await store.search("时轨").value
        #expect(store.searchPhase == .loaded && store.results.count == 1 && store.hasMoreResults)
        await store.loadMore().value
        #expect(store.results.count == 2 && !store.hasMoreResults)

        let card = try #require(store.results.first { $0.title == "时轨之门" })
        await store.openDetail(for: card, autoProbe: true).value
        let loaded = try #require(store.selectedTitle)
        #expect(!loaded.needsDetailLoad && loaded.offers[0].lines.count == 3)
        #expect(store.rankedProbeResults(for: loaded).count == 3)

        // Prepare playbackSource for episode 2 on line1 explicitly, simulate active playback at 185.5 s.
        let line1Selection = VodLineSelection(sourceID: s1.id, vodID: "10", lineName: "line1", lineIndex: 0)
        let stable = try #require(store.playbackSource(for: loaded, episode: 2, line: line1Selection))
        playingURL = stable.url
        playingPos = 185.5

        // Switching to a line lacking episode 2 (short_line) or an unknown line is rejected without mutating vod_item (#28).
        let shortSel = VodLineSelection(sourceID: s1.id, vodID: "10", lineName: "short_line", lineIndex: 2)
        let bogusSel = VodLineSelection(sourceID: UUID(), vodID: "999", lineName: "nope", lineIndex: 0)
        #expect(store.switchLine(bogusSel, for: loaded) == false)
        #expect(store.switchLine(shortSel, for: loaded) == false)
        #expect(store.storedItem(for: stable.url)?.line == "line1")

        // Valid switch to line2 keeps `isSwitchingLine == true` until async reopen finishes (#28).
        let revBefore = registry.resolutionCacheRevision
        let line2Selection = VodLineSelection(sourceID: s1.id, vodID: "10", lineName: "line2", lineIndex: 1)
        let didReopen = store.switchLine(line2Selection, for: loaded)
        #expect(didReopen)
        #expect(store.isSwitchingLine == true, "isSwitchingLine must remain true while async reopen is in flight")
        #expect(registry.resolutionCacheRevision != revBefore, "Line switch must invalidate DriveResolutionCache revision")
        #expect(reopened.count == 1 && reopened[0].url == stable.url && reopened[0].position == 185.5)
        #expect(store.storedItem(for: stable.url)?.line == "line2")

        // Complete the reopen task -> isSwitchingLine clears deterministically.
        reopenGate.continuation.finish()
        await lastReopenTask?.value
        _ = await wait { !store.isSwitchingLine }
        #expect(store.isSwitchingLine == false)

        // Resolving after switching line yields line2's fresh episode 2 URL!
        let resolvedAfterSwitch = try await registry.resolve(stable)
        #expect(resolvedAfterSwitch.url.path == "/l2/2.m3u8")
    }

    @Test func vodStoreEdgeCasesCancellationManualPrioritySourcePruningWatchSummaryAndContinuity() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-store-edges")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dbURL = folder.appendingPathComponent("library.sqlite")
        let prefsURL = folder.appendingPathComponent("preferences.json")

        let failHits = OSAllocatedUnfairLock(initialState: 0)
        let failingServer = try LoopbackHTTPServer { _ in
            failHits.withLock { $0 += 1 }
            return .init(status: 500, headers: [:], body: Data())
        }
        let serverA = try LoopbackHTTPServer { request in
            switch request.path {
            case "/fast.mp4":
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 4096))
            case "/slow.mp4":
                // Held connection does not block LoopbackHTTPServer's serial queue so /fast.mp4 completes immediately.
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 4096), truncatedAfter: 0)
            case "/api.php/provide/vod/":
                return .json([
                    "code": 1, "page": 1, "pagecount": 1, "limit": "20", "total": 1,
                    "list": [[
                        "vod_id": "1", "vod_name": "时轨之门 第二季", "vod_year": "2024",
                        "vod_play_from": "line1$$$line2",
                        "vod_play_url": "第01集$http://\(request.header("host") ?? "127.0.0.1")/fast.mp4#第02集$http://\(request.header("host") ?? "127.0.0.1")/fast.mp4$$$第01集$http://\(request.header("host") ?? "127.0.0.1")/slow.mp4#第02集$http://\(request.header("host") ?? "127.0.0.1")/slow.mp4",
                    ]],
                ])
            default:
                return .notFound
            }
        }
        let baseA = try await serverA.start()
        let baseFail = try await failingServer.start()
        defer {
            serverA.releaseTruncated()
            serverA.stop()
            failingServer.stop()
        }

        let prefs = FlayerPreferencesStore(fileURL: prefsURL)
        let registry = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: dbURL, drives: registry)
        defer { library.close() }
        let probe = VodProbe(perLineTimeout: 5, maxSampleBytes: 4096)
        let store = VodStore(preferences: { prefs }, library: library, client: VodCMSClient(timeout: 5), probe: probe)
        defer { store.itemStore.close() }
        store.isEnabled = true
        store.register(in: registry)

        let srcA = try store.addSource(address: baseA.absoluteString, name: "源 A", testImmediately: false)
        let srcFail = try store.addSource(address: baseFail.absoluteString, name: "故障源", testImmediately: false)

        // 1. Search with one failing source, then remove the failing source -> retryFailedSources must NOT hit it (#5).
        await store.search("时轨").value
        #expect(store.searchFailures.count == 1 && store.searchFailures[0].source.id == srcFail.id)
        let hitsBeforeRemove = failHits.withLock { $0 }
        store.removeSource(id: srcFail.id)
        #expect(store.searchFailures.isEmpty)
        await store.retryFailedSources().value
        #expect(failHits.withLock { $0 } == hitsBeforeRemove, "Removed source must never be re-queried on retryFailedSources")

        // 2. Manual line wins even while it has NOT finished probing and line1 finishes probing first (#4)!
        let loaded = try #require(store.results.first)
        let line2Sel = VodLineSelection(sourceID: srcA.id, vodID: "1", lineName: "line2", lineIndex: 1)
        store.switchLine(line2Sel, for: loaded, reopenIfPlaying: false)

        let probeTask = store.probeLines(for: loaded)
        _ = await wait { !store.rankedProbeResults(for: loaded).isEmpty }
        #expect(store.rankedProbeResults(for: loaded).count == 1, "line1 must have finished probing while line2 is still pending")
        #expect(store.chosenLine(for: loaded) == line2Sel, "Hand-picked line2 must win even when line1 finishes probing first")

        // 3. closeDetail immediately resets isProbingLines and cancels probing cleanly (#3).
        store.closeDetail()
        #expect(store.isProbingLines == false && store.selectedTitle == nil)
        serverA.releaseTruncated()
        await probeTask.value
        #expect(store.isProbingLines == false)

        // 4. openDetail followed immediately by closeDetail does not leave stale state or start probing (#3).
        let dTask = store.openDetail(for: loaded, autoProbe: true)
        store.closeDetail()
        await dTask.value
        #expect(store.selectedTitle == nil && store.isLoadingDetail == false && store.isProbingLines == false)

        // 5. URL continuity across source reorder / spelling variation (#27):
        // Play Episode 1 under Source A ("时轨之门 第二季", 2024), then construct a card whose first offer is Source B ("時軌之門 S02", 2024).
        let ep1FromA = try #require(store.playbackSource(for: loaded, episode: 1))
        let srcB = try store.addSource(address: "https://b.example.invalid", name: "源 B", testImmediately: false)
        let variantTitle = VodTitle(
            id: loaded.id,
            titleKey: loaded.titleKey,
            title: "時軌之門 S02",
            year: 2024,
            season: 2,
            offers: [VodOffer(
                source: srcB, vodID: "201", title: "時軌之門 S02", year: 2024,
                lines: [VodPlayLine(index: 0, name: "line_m3u8", episodes: [
                    VodEpisode(number: 1, label: "第01集", streamURL: URL(string: "https://cdn-b.example.invalid/1.m3u8")!),
                    VodEpisode(number: 2, label: "第02集", streamURL: URL(string: "https://cdn-b.example.invalid/2.m3u8")!),
                ])],
                detailLoaded: true
            )]
        )
        let ep1FromB = try #require(store.playbackSource(for: variantTitle, episode: 1))
        #expect(ep1FromB.url == ep1FromA.url, "Switching/reordering sources with spelling variations must reuse exact stable URL")
        let ep2FromB = try #require(store.playbackSource(for: variantTitle, episode: 2))
        #expect(ep2FromB.url.lastPathComponent.contains("时轨之门 第二季"), "Sibling episode reuses canonical title for Home grouping")

        // 6. watchSummary works on unloaded search cards, keeps partial 24-ep series unfinished, and isFilm respects season (#26).
        let ep1Resume = try #require(MediaPersistence.resumeSource(ep1FromA))
        library.notePlaybackOpened(source: ep1FromA, resumeSource: ep1Resume)
        library.saveResumePosition(source: ep1Resume, seconds: 2350, duration: 2400) // >= 95% -> watched!
        let ep2Resume = try #require(MediaPersistence.resumeSource(ep2FromB))
        library.notePlaybackOpened(source: ep2FromB, resumeSource: ep2Resume)
        library.saveResumePosition(source: ep2Resume, seconds: 300, duration: 2400) // resumable at 12.5%!

        // Unloaded search card (maxEpisodeCount == 0, detailLoaded == false) still surfaces watched ep 1 & resume ep 2!
        let unloadedCard = VodTitle(
            id: loaded.id, titleKey: loaded.titleKey, title: loaded.title, year: 2024, season: 2,
            offers: [VodOffer(source: srcA, vodID: "1", title: loaded.title, year: 2024, lines: [], detailLoaded: false)]
        )
        let unloadedSummary = store.watchSummary(for: unloadedCard)
        #expect(unloadedSummary.watchedEpisodes == [1])
        #expect(unloadedSummary.resumeEpisode == 2 && unloadedSummary.resumePosition == 300)
        #expect(unloadedSummary.isFinished == false)

        // Multi-episode series with ONLY ep 1 watched (and ep 2 cleared) is NOT finished until final episode is watched.
        library.saveResumePosition(source: ep2Resume, seconds: 0, duration: 2400)
        let partialSummary = store.watchSummary(for: loaded) // 2-episode series, only ep 1 watched
        #expect(partialSummary.watchedEpisodes == [1] && partialSummary.isFinished == false && partialSummary.cardProgress == nil)
        library.markWatched(url: ep2FromB.url, watched: true)
        let completeSummary = store.watchSummary(for: loaded)
        #expect(completeSummary.watchedEpisodes == [1, 2] && completeSummary.isFinished == true && completeSummary.cardProgress == 1.0)

        // Season-tagged 1-episode airing series is NOT a film (#26).
        let airingSeasonTitle = VodTitle(
            id: "m:airing|s2|2025", titleKey: "airing000001", title: "星环战记 第2季", year: 2025, season: 2,
            offers: [VodOffer(
                source: srcA, vodID: "9", title: "星环战记 第2季", year: 2025,
                lines: [VodPlayLine(index: 0, name: "line1", episodes: [
                    VodEpisode(number: 1, label: "第01集", streamURL: URL(string: "https://cdn.example.invalid/air1.m3u8")!),
                ])],
                detailLoaded: true
            )]
        )
        #expect(airingSeasonTitle.isFilm == false)

        // 7. Removing/disabling a source strips its offers, selections, and probe results (#5).
        let revBeforeDisable = registry.resolutionCacheRevision
        store.setSourceEnabled(false, id: srcA.id)
        #expect(store.manualSelections[loaded.titleKey] == nil)
        #expect(store.results.allSatisfy { $0.offers.allSatisfy { $0.source.id != srcA.id } })
        #expect(registry.resolutionCacheRevision != revBeforeDisable)
    }

    @Test func lazySessionVodIsNotInstantiatedWhileVodDisabled() throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-lazy-session")
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        #expect(prefs.value.vodEnabled == false)

        let controller = PlaybackCoordinator(library: MediaLibrary(databaseURL: folder.appendingPathComponent("lib.sqlite")))
        defer { controller.library.close() }
        let session = FlayerSession(controller: controller)
        prefs.attach(to: session)
        #expect(session.hasVodLoaded == false, "Launch with vodEnabled == false must not eagerly instantiate session.vod")

        // Toggling vodEnabled true instantiates and registers on demand.
        prefs.value.vodEnabled = true
        #expect(session.hasVodLoaded == true)
    }

    @Test func vodStorePaginationRetryClearMidProbeFallbackAndProviderCancel() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-store-races")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dbURL = folder.appendingPathComponent("library.sqlite")
        let prefsURL = folder.appendingPathComponent("preferences.json")

        let page2Arrived = AsyncStream<Void>.makeStream()
        let page2Gate = VodTestGate()
        let page2ShouldFail = OSAllocatedUnfairLock(initialState: true)
        let cancelArrived = AsyncStream<Void>.makeStream()

        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/api.php/provide/vod/":
                if request.query["ac"] == "detail", request.query["ids"] == "hang" {
                    cancelArrived.continuation.yield()
                    return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(repeating: 0x20, count: 64), truncatedAfter: 4)
                }
                if request.query["ac"] == "videolist" {
                    let pg = request.query["pg"] ?? "1"
                    if pg == "1" {
                        let host = request.header("host") ?? "127.0.0.1"
                        return .json([
                            "code": 1, "page": 1, "pagecount": 3, "limit": "20", "total": 3,
                            "list": [[
                                "vod_id": "1", "vod_name": "时轨之门", "vod_year": "2024",
                                "vod_play_from": "good$$$broken",
                                "vod_play_url": "第01集$http://\(host)/good.mp4$$$第01集$http://\(host)/broken.mp4",
                            ]],
                        ])
                    }
                    page2Arrived.continuation.yield()
                    page2Gate.wait(timeout: 3)
                    if page2ShouldFail.withLock({ $0 }) {
                        return .init(status: 500, headers: [:], body: Data())
                    }
                    return .json([
                        "code": 1, "page": 2, "pagecount": 3, "limit": "20", "total": 3,
                        "list": [["vod_id": "2", "vod_name": "晴空物语", "vod_year": "2023"]],
                    ])
                }
                return .notFound
            case "/good.mp4":
                return .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(repeating: 0x47, count: 4096))
            case "/broken.mp4":
                return .notFound
            default:
                return .notFound
            }
        }
        let base = try await server.start()
        defer {
            page2Gate.open()
            server.releaseTruncated()
            server.stop()
        }

        let prefs = FlayerPreferencesStore(fileURL: prefsURL)
        let registry = RemoteDriveRegistry()
        let library = MediaLibrary(databaseURL: dbURL, drives: registry)
        defer { library.close() }

        var playingURL: URL?
        var reopenedPos: [Double?] = []
        let store = VodStore(
            preferences: { prefs },
            library: library,
            client: VodCMSClient(timeout: 5),
            probe: VodProbe(perLineTimeout: 5, maxSampleBytes: 4096),
            currentPlaybackURL: { playingURL },
            currentPlaybackPosition: { 0.0 },
            reopen: { _, pos in reopenedPos.append(pos); return Task {} }
        )
        defer { store.itemStore.close() }
        store.isEnabled = true
        store.register(in: registry)
        let src = try store.addSource(address: base.absoluteString, name: "源 A", testImmediately: false)

        // 1. Page 2 failure surfaces searchFailures and does NOT advance currentPage (#29).
        await store.search("时轨").value
        #expect(store.currentPage == 1 && store.hasMoreResults)
        page2Gate.open()
        await store.loadMore().value
        #expect(store.currentPage == 1, "All-failing page 2 must not increment currentPage")
        #expect(store.searchFailures.count == 1)
        #expect(store.isLoadingMore == false)

        // 2. Starting retryFailedSources while loadMore is in flight resets isLoadingMore == false (#29).
        page2Gate.close()
        let slowLoadMore = store.loadMore()
        var p2It = page2Arrived.stream.makeAsyncIterator()
        _ = await p2It.next()
        #expect(store.isLoadingMore == true)
        page2ShouldFail.withLock { $0 = false }
        let retryTask = store.retryFailedSources()
        #expect(store.isLoadingMore == false, "retryFailedSources must reset isLoadingMore")
        page2Gate.open()
        await slowLoadMore.value
        await retryTask.value
        #expect(store.isLoadingMore == false && store.searchPhase == .loaded)

        // 3. Hand-picked line falls back to playable line once probed `playable == false` (#4).
        let title = try #require(store.results.first { $0.title == "时轨之门" })
        let brokenSel = VodLineSelection(sourceID: src.id, vodID: "1", lineName: "broken", lineIndex: 1)
        let goodSel = VodLineSelection(sourceID: src.id, vodID: "1", lineName: "good", lineIndex: 0)
        store.switchLine(brokenSel, for: title, reopenIfPlaying: false)
        #expect(store.chosenLine(for: title) == brokenSel, "Before probing, manual pick wins")
        await store.probeLines(for: title).value
        #expect(store.chosenLine(for: title) == goodSel, "Once manual line probes unplayable, chosenLine falls back to playable line")

        // 4. Switching line at position == 0.0 forwards explicit `0.0` (not `nil`) to reopen (#28).
        let stable = try #require(store.playbackSource(for: title, episode: 1, line: goodSel))
        playingURL = stable.url
        #expect(!store.switchLine(brokenSel, for: title), "Never reopen a known-unplayable route")
        let didSwitch = store.switchLine(goodSel, for: title)
        #expect(didSwitch && reopenedPos == [0.0])

        // 5. clearSessionState clears probe results and never lets cancelled probes resurrect state (#3).
        store.clearSessionState()
        #expect(store.probeResultsByTitleKey.isEmpty && store.manualSelections.isEmpty)

        // 6. Cancelling VodDriveProvider.resolve propagates CancellationError (not sourceUnavailableError) (#32).
        try store.itemStore.save(VodItemRecord(
            path: stable.url.absoluteString,
            titleKey: title.titleKey,
            title: title.title,
            year: title.year,
            sourceID: src.id,
            vodID: "hang",
            line: "good",
            episode: 0,
            episodeLabel: "正片"
        ), persistHistory: false)
        let provider = store.makeProvider()
        let resolveTask = Task { try await provider.resolve(stable) }
        var cancelIt = cancelArrived.stream.makeAsyncIterator()
        _ = await cancelIt.next()
        resolveTask.cancel()
        do {
            _ = try await resolveTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected!
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
    }
}
