import Foundation
import Testing
@testable import Flayer

@Suite("Unified read-only library and poster wall")
@MainActor struct LibraryCatalogTests {
    private let fm = FileManager.default

    private func directory(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func film(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try Data("inert media marker".utf8).write(to: url)
        return url
    }
    private func db(_ root: URL) -> MediaLibrary { MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite")) }

    @Test func lateCatalogScanCannotReplaceAnotherConnectionsNewerSnapshot() async throws {
        let home = try ArtworkTestSupport.scratchFolder("wall")
        defer { try? fm.removeItem(at: home) }
        let folderURL = try directory(home, "root")
        let first = db(home)
        defer { first.close() }
        let requested = try first.registerCatalogFolder(folderURL, kind: .local)
        let connection = try #require(first.database)
        let pending = try first.durableScanScope(requested, in: connection).folder
        let second = db(home)
        defer { second.close() }
        _ = try film(folderURL, "时轨之门.mkv")
        #expect(await second.scanFolder(requested) == .completed)
        let committed = try second.catalogPage()
        #expect(committed.cards.count == 1)
        _ = try film(folderURL, "晴空物语.mkv")
        await #expect(throws: LibraryCatalogError.sourceChanged) {
            try await first.scanCatalog(pending, kind: .local)
        }
        let retained = try first.catalogPage()
        #expect(retained.cards == committed.cards)
        #expect(retained.next == committed.next)
        // A new request, even with an old UI value, acquires the current generation.
        #expect(await first.scanFolder(requested) == .completed)
        #expect(try first.catalogPage().cards.count == 2)
    }

    // Pace only the pending task's default-executor work (CatalogWalk.next).
    // The real MainActor scanner, its TEMP stage and the peer SQLite writer stay independent.
    private final class WalkTurns: TaskExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private let queue = DispatchQueue(label: "FlayerTests.catalog.walk")
        private var held: [UnownedJob] = []
        private var opened = false

        func enqueue(_ job: consuming ExecutorJob) {
            let next = UnownedJob(job)
            lock.withLock {
                if opened { dispatch(next) } else { held.append(next) }
            }
        }

        private func dispatch(_ job: UnownedJob) {
            queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }

        func advance() {
            lock.withLock {
                if !held.isEmpty { dispatch(held.removeFirst()) }
            }
        }

        func finish() {
            lock.withLock {
                opened = true
                for job in held { dispatch(job) }
                held.removeAll()
            }
        }
    }

    private func requireStage(_ connection: SQLiteDatabase, owner: Int64, turns: WalkTurns) async throws {
        func staged() -> Bool {
            (try? connection.scalarInt("SELECT 1 FROM library_catalog_stage WHERE owner=? LIMIT 1", [.integer(owner)])) == 1
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !staged(), ContinuousClock.now < deadline {
            try Task.checkCancellation()
            turns.advance()
            await Task.yield()
        }
        try #require(staged())
    }

    @Test(arguments: ["before", "during", "blob"])
    func be3UnreadablePublicationFencesEachRootOnce(_ phase: String) async throws {
        let home = try ArtworkTestSupport.scratchFolder("wall-publications")
        defer { try? fm.removeItem(at: home) }
        let library = db(home), peer = db(home)
        defer { library.close(); peer.close() }
        let folder = try directory(home, "series")
        let a = try library.registerCatalogFolder(folder, kind: .local)
        let b = try library.registerCatalogFolder(directory(home, "other"), kind: .local)
        let connection = try #require(library.database), writer = try #require(peer.database)
        let key = SQLiteValue.text("library.catalog.publications.v1")
        func generations() throws -> [String: String] {
            let json = try #require(try writer.scalarString("SELECT value FROM settings WHERE key=?", [key]))
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
        }
        func damage() throws {
            let value: SQLiteValue = phase == "blob" ? .blob(Data([0xff])) : .text("{")
            try writer.run("UPDATE settings SET value=? WHERE key=?", [value, key])
        }

        _ = try film(folder, "时轨之门.mkv")
        try #require(await library.scanFolder(a) == .completed)
        let before = try generations()
        let cards = try library.catalogPage().cards
        _ = try film(folder, "晴空物语.mkv")
        if phase == "during" {
            let turns = WalkTurns()
            let pending = Task { await withTaskExecutorPreference(turns) { await library.scanFolder(a) } }
            defer { pending.cancel(); turns.finish() }
            try await requireStage(connection, owner: a.id, turns: turns)
            try damage()
            turns.finish()
            #expect(await pending.value == .failed)
        } else {
            try damage()
            #expect(await library.scanFolder(a) == .failed)
        }
        #expect(library.catalogScanErrors[a.id] == .sourceChanged)
        #expect(try library.catalogPage().cards == cards)
        // Check from a second connection: throwing inside the repair transaction would roll it back.
        let renewed = try? generations()
        for id in [String(a.id), String(b.id)] {
            #expect(renewed?[id].flatMap { UUID(uuidString: $0) } != nil)
            #expect(renewed?[id] != before[id])
        }
        #expect(await library.scanFolder(a) == .completed)
        #expect(library.catalogScanErrors[a.id] == nil)
        #expect(try library.catalogPage().cards.count == 2)
        let after = try generations()
        #expect(after[String(b.id)] == renewed?[String(b.id)])
    }

    @Test func lateParentScanCannotResurrectAChildsRemovedFile() async throws {
        let home = try ArtworkTestSupport.scratchFolder("wall-nested")
        defer { try? fm.removeItem(at: home) }
        let root = try directory(home, "parent")
        let nested = try directory(root, "child")
        let video = try film(nested, "时轨之门.mkv")
        let first = db(home)
        defer { first.close() }
        let parent = try first.registerCatalogFolder(root, kind: .local)
        let child = try first.registerCatalogFolder(nested, kind: .local)
        let connection = try #require(first.database)
        let second = db(home)
        defer { second.close() }
        try #require(await second.scanFolder(child) == .completed)
        try #require(try second.catalogCount(folderID: child.id) == 1)
        let turns = WalkTurns()
        let pending = Task {
            await withTaskExecutorPreference(turns) { await first.scanFolder(parent) }
        }
        defer { pending.cancel(); turns.finish() }
        // Hold EOF after the parent indexed the original file, then publish the real child rescan.
        try await requireStage(connection, owner: child.id, turns: turns)
        try fm.removeItem(at: video)
        try #require(await second.scanFolder(child) == .completed)
        let committed = try second.catalogPage(folderID: child.id)
        try #require(committed.cards.isEmpty && second.item(for: video)?.folderID == nil)
        turns.finish()
        #expect(await pending.value == .failed)
        #expect(first.catalogScanErrors[parent.id] == .sourceChanged)
        #expect(try first.catalogPage(folderID: child.id).cards == committed.cards)
        #expect(first.item(for: video)?.folderID == nil)
        #expect(await first.scanFolder(parent) == .completed)
        #expect(try first.catalogCount() == 0)
    }

    @Test(arguments: [false, true])
    func lateChildScanTracksNestedPublicationsButNotUnrelatedScans(overlap: Bool) async throws {
        let home = try ArtworkTestSupport.scratchFolder("wall-owners")
        defer { try? fm.removeItem(at: home) }
        let root = try directory(home, "parent")
        let nested = try directory(root, "child")
        let unrelated = try directory(home, "unrelated")
        let video = try film(nested, "时轨之门.mkv")
        _ = try film(unrelated, "星环战记.mkv")
        let first = db(home)
        defer { first.close() }
        let parent = try first.registerCatalogFolder(root, kind: .local)
        let child = try first.registerCatalogFolder(nested, kind: .local)
        let other = try first.registerCatalogFolder(unrelated, kind: .local)
        let connection = try #require(first.database)
        let second = db(home)
        defer { second.close() }
        try #require(await second.scanFolder(child) == .completed)
        let original = try #require(second.item(for: video))
        let before = try second.durableScanScope(child, in: try #require(second.database)).folder.lastScan
        let turns = WalkTurns()
        let pending = Task {
            await withTaskExecutorPreference(turns) { await first.scanFolder(child) }
        }
        defer { pending.cancel(); turns.finish() }
        try await requireStage(connection, owner: child.id, turns: turns)

        let newerBytes = Data(repeating: 1, count: Int(original.fileSize) + 16)
        if overlap { try newerBytes.write(to: video) }
        try #require(await second.scanFolder(overlap ? parent : other) == .completed)
        let whileHeld = try second.durableScanScope(child, in: try #require(second.database)).folder.lastScan
        #expect(whileHeld == before) // A parent's publication is not a full child scan.
        turns.finish()
        let outcome = await pending.value
        #expect(outcome == (overlap ? .failed : .completed))
        #expect(first.catalogScanErrors[child.id] == (overlap ? .sourceChanged : nil))
        #expect(first.item(for: video)?.fileSize == (overlap ? Int64(newerBytes.count) : original.fileSize))
    }

    @Test func fourKindsOneIndexNoPayloadProbesStableAfterReopen() async throws {
        let home = try ArtworkTestSupport.scratchFolder("wall")
        defer { try? fm.removeItem(at: home) }
        let first = db(home)
        var probes = 0
        first.metadataProbe = { _ in probes += 1; throw CancellationError() }
        let types: [LibraryCatalogRootKind] = [.local, .quarkFS, .cloudDrive2, .webDAV]
        var pairs: [(LibraryFolder, URL)] = []
        for type in types {
            let root = try directory(home, type.rawValue)
            let url = try film(root, "Silent.Harbor.2014.mkv")
            _ = try film(root, "not-a-video.mp3")
            _ = try film(root, "not-a-film.m3u")
            pairs.append((try await first.registerCatalogRoot(root, kind: type), url))
        }
        await first.scanAllFolders()
        let page = try first.catalogPage()
        #expect(probes == 0 && page.cards.count == 4 && page.next == nil)
        #expect(Set(page.cards.map(\.rootKind.rawValue)) == Set(types.map(\.rawValue)))
        let id = try #require(first.item(for: pairs[1].1)?.id)
        first.saveResumePosition(source: MediaSource(url: pairs[1].1), seconds: 37, duration: 140)
        #expect(try first.registerCatalogFolder(pairs[1].0.url, kind: .quarkFS).id == pairs[1].0.id)
        #expect(await first.scanFolder(pairs[1].0) == .completed && first.item(for: pairs[1].1)?.id == id)
        first.close()
        let again = db(home); defer { again.close() }
        let card = try #require(try again.catalogPage().cards.first { $0.id == id })
        #expect(card.resumeSeconds == 37)
        let request = try await again.catalogPlaybackRequest(id: id)
        if case .files(let urls) = request.source { #expect(urls == [pairs[1].1]) }
        else { Issue.record("Must open the existing file route, not a browser/provider") }
        #expect(request.autoplay && !request.appendToPlaylist && request.startTime == nil)
        #expect(try Data(contentsOf: pairs[1].1) == Data("inert media marker".utf8))
        #expect(Set(try fm.contentsOfDirectory(atPath: pairs[1].0.url.path)) == ["Silent.Harbor.2014.mkv","not-a-video.mp3","not-a-film.m3u"])
    }

    @Test func moreThanFiveHundredAllPagesWithoutRepeatOrShiftingAfterInsert() throws {
        let home = try ArtworkTestSupport.scratchFolder("pages"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let root = try directory(home, "catalog")
        let folder = try library.registerCatalogFolder(root, kind: .local)
        let sql = try #require(library.database)
        try sql.transaction {
            for n in 1...521 {
                try sql.run("INSERT INTO media(path,title,folder_id) VALUES(?,?,?)",
                            [.text(root.appendingPathComponent("\(n).mkv").path), .text("Film \(n)"), .integer(folder.id)])
                try sql.run("INSERT INTO library_catalog_video VALUES(?,?)", [.integer(sql.lastInsertRowID), .integer(folder.id)])
            }
            try sql.run("INSERT INTO media(path,title) VALUES(?,?)", [.text("/offline/history-only.mkv"), .text("history only")])
        }
        let first = try library.catalogPage(limit: 60)
        var ids = first.cards.map(\.id), next = first.next
        try sql.run("INSERT INTO media(path,title,folder_id) VALUES(?,?,?)", [.text(root.appendingPathComponent("new.mkv").path), .text("New"), .integer(folder.id)])
        try sql.run("INSERT INTO library_catalog_video VALUES(?,?)", [.integer(sql.lastInsertRowID), .integer(folder.id)])
        while let cursor = next {
            let page = try library.catalogPage(after: cursor, limit: 60)
            ids += page.cards.map(\.id); next = page.next
        }
        #expect(ids.count == 521 && Set(ids).count == 521 && ids == ids.sorted(by: >))
        #expect(try library.catalogPage(limit: 1).cards.first?.title == "New")
        #expect(throws: LibraryCatalogError.invalidPageSize) { try library.catalogPage(limit: 201) }
        #expect(throws: LibraryCatalogError.invalidPageSize) { try library.catalogPage(limit: 0) }
    }

    @Test func deepPageSeeksPrimaryKeyRatherThanCountingSkippedRows() throws {
        let home = try ArtworkTestSupport.scratchFolder("wall-seek"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let folder = try library.registerCatalogFolder(try directory(home, "Media"), kind: .local)
        let sql = try #require(library.database)
        try sql.transaction {
            try sql.run("""
                WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<20000)
                INSERT INTO media(path,title,folder_id) SELECT ? || '/' || n || '.mkv','Film ' || n,? FROM seq
                """, [.text(folder.url.path), .integer(folder.id)])
            try sql.run("INSERT INTO library_catalog_video SELECT id,folder_id FROM media WHERE folder_id=?", [.integer(folder.id)])
        }
        func work(before id: Int64) throws -> (rows: Int, steps: Int) {
            let page = try sql.prepare(MediaLibrary.catalogPageSQL(hasCursor: true))
            try page.bind([.integer(id), .integer(61)])
            var rows = 0
            while try page.step() { rows += 1 }
            return (rows, page.virtualMachineSteps)
        }
        let shallow = try work(before: 19000), deep = try work(before: 180)
        #expect(shallow.rows == 61 && deep.rows == 61)
        #expect(deep.steps <= shallow.steps + 20 && deep.steps < 4000)
        print("catalog-wall sqlite-vm rows=20000 returned=61 before19000=\(shallow.steps) before180=\(deep.steps)")
    }

    @Test func partialDisconnectedAndCancelledScansDoNotEraseHistory() async throws {
        let home = try ArtworkTestSupport.scratchFolder("catalog-scan"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let root = try directory(home, "Mounted"), video = try film(root, "Night.Shift.2020.mkv")
        let configured = try library.registerCatalogFolder(root, kind: .webDAV)
        #expect(await library.scanFolder(configured) == .completed)
        let original = try #require(library.item(for: video)), stamp = library.folders.first?.lastScan
        library.saveResumePosition(source: MediaSource(url: video), seconds: 33, duration: 150)
        let offline = home.appendingPathComponent("Offline", isDirectory: true)
        try fm.moveItem(at: root, to: offline)
        #expect(await library.scanFolder(configured) == .failed)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        #expect(await library.scanFolder(configured) == .failed) // an empty offline mountpoint
        let retained = try library.catalogPage().cards.map(\.id)
        #expect(library.folders.first?.lastScan == stamp && retained == [original.id])
        await #expect(throws: LibraryCatalogError.itemUnavailable) { try await library.catalogPlaybackRequest(id: original.id) }
        let task = Task { () -> MediaLibrary.ScanOutcome in
            withUnsafeCurrentTask { $0?.cancel() }; return await library.scanFolder(configured)
        }
        #expect(await task.value == .cancelled)
        let local = try library.registerCatalogFolder(root, kind: .local)
        #expect(await library.scanFolder(local) == .completed)
        #expect(try library.catalogPage().cards.isEmpty)
        #expect(library.item(for: video)?.resumePosition == 33) // removed membership, not history
        _ = try film(root, video.lastPathComponent)
        #expect(await library.scanFolder(local) == .completed)
        #expect(try library.catalogPage().cards.first?.id == original.id)
    }

    @Test func nestedRootsRecursionAndSymlinks() async throws {
        let home = try ArtworkTestSupport.scratchFolder("roots"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let root = try directory(home, "Library"), sub = try directory(root, "Nested"), foreign = try directory(home, "Other")
        let a = try film(root, "A.2014.mkv"), b = try film(sub, "B.2014.mkv"), c = try film(foreign, "C.2014.mkv")
        try fm.createSymbolicLink(at: root.appendingPathComponent("other"), withDestinationURL: foreign)
        try fm.createSymbolicLink(at: root.appendingPathComponent("fake.mkv"), withDestinationURL: c)
        let parent = try library.registerCatalogFolder(root, kind: .local, recursive: false)
        #expect(await library.scanFolder(parent) == .completed)
        #expect(try library.catalogPage().cards.count == 1)
        let recursive = try library.registerCatalogFolder(root, kind: .local)
        let child = try library.registerCatalogFolder(sub, kind: .cloudDrive2)
        #expect(await library.scanFolder(recursive) == .completed)
        #expect(await library.scanFolder(child) == .completed)
        #expect(try library.catalogPage().cards.count == 2)
        #expect(library.item(for: b)?.folderID == child.id && library.item(for: a)?.folderID == parent.id)
        #expect(throws: LibraryCatalogError.rootUnavailable) { try library.registerCatalogFolder(root.appendingPathComponent("other"), kind: .local) }
        #expect(throws: LibraryCatalogError.invalidRoot) { try library.registerCatalogFolder(URL(string: "https://example.invalid/archive")!, kind: .webDAV) }
        let id = try #require(library.item(for: a)?.id)
        try fm.removeItem(at: a); try fm.createSymbolicLink(at: a, withDestinationURL: c)
        await #expect(throws: LibraryCatalogError.itemUnavailable) { try await library.catalogPlaybackRequest(id: id) }
    }

    @Test func existingNestedLibraryKeepsItsMusicAndOwnerWhileWallUsesSelectedRoot() async throws {
        let home = try ArtworkTestSupport.scratchFolder("legacy-catalog"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let root = try directory(home, "Library"), nested = try directory(root, "Already configured")
        let song = try film(nested, "Track.mp3"), movie = try film(nested, "Film.2011.mkv")
        let legacy = try #require(library.addFolder(nested))
        library.metadataProbe = { _ in throw CocoaError(.fileReadUnknown) }
        #expect(await library.scanFolder(legacy) == .completed)
        let songID = try #require(library.item(for: song)?.id), movieID = try #require(library.item(for: movie)?.id)
        let outer = try library.registerCatalogFolder(root, kind: .cloudDrive2)
        #expect(await library.scanFolder(outer) == .completed)
        #expect(await library.scanFolder(legacy) == .completed)
        #expect(library.item(for: movie)?.folderID == legacy.id && library.item(for: song)?.id == songID)
        let cards = try library.catalogPage().cards
        #expect(cards.map(\.id) == [movieID] && cards.first?.folderID == outer.id)
        await #expect(throws: LibraryCatalogError.itemUnavailable) { try await library.catalogPlaybackRequest(id: songID) }
        _ = try await library.catalogPlaybackRequest(id: movieID)
    }

    @Test func nfoAndLocalPosterWinIncludingUnusableHigherPriorityCandidate() async throws {
        let home = try ArtworkTestSupport.scratchFolder("local-art"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let root = try directory(home, "Wall"), url = try film(root, "Wrong.Name.2009.mkv")
        try Data("<movie><title>Local Cut</title><year>2014</year></movie>".utf8).write(to: root.appendingPathComponent("movie.nfo"))
        try Data("not an image".utf8).write(to: root.appendingPathComponent("poster.jpg"))
        try ArtworkTestSupport.png(width: 80, height: 120).write(to: root.appendingPathComponent("poster.png"))
        let folder = try library.registerCatalogFolder(root, kind: .local)
        #expect(await library.scanFolder(folder) == .completed)
        let id = try #require(library.item(for: url)?.id)
        let transport = FakeArtworkTransport(), credentials = RecordingCredentials()
        let service = OnlineArtworkService.fake(transport: transport, clock: FakeArtworkClock(), keys: .fake(store: credentials))
        let result = try await library.catalogDetail(id: id, allowTMDB: true, service: service)
        #expect(result.title == "Local Cut" && result.year == 2014 && result.usedNFO)
        #expect(result.poster?.width == 80 && result.posterSource == .sidecar && result.online == .completeLocally)
        #expect(transport.count == 0 && credentials.reads == 0)
    }

    @Test func mixedSourcesUseOnlyMissingFieldsAndExistingGatedTMDBClient() async throws {
        let home = try ArtworkTestSupport.scratchFolder("mixed-art"); defer { try? fm.removeItem(at: home) }
        let library = db(home); defer { library.close() }
        let root = try directory(home, "Private-Mount"), url = try film(root, "Silent.Harbor.2014.mkv")
        let folder = try library.registerCatalogFolder(root, kind: .quarkFS)
        #expect(await library.scanFolder(folder) == .completed)
        let id = try #require(library.item(for: url)?.id)
        var router = FakeArtworkTransport.Router()
        router.tmdbMovies = [OnlineFixtures.tmdbMovie(id: 11, title: "Silent Harbor", date: "2014-01-01")]
        let transport = FakeArtworkTransport(router), gate = OnlineArtworkSwitch(isOn: true)
        let service = OnlineArtworkService.fake(transport: transport, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key), isSwitchOn: { gate.isOn })
        let off = try await library.catalogDetail(id: id, service: service)
        #expect(off.poster == nil && off.online == .notRequested && transport.count == 0)
        gate.isOn = false
        #expect(try await library.catalogDetail(id: id, allowTMDB: true, service: service).online == .unavailable)
        #expect(transport.count == 0)
        gate.isOn = true
        let poster = root.appendingPathComponent("poster.png")
        try ArtworkTestSupport.png(width: 81, height: 120).write(to: poster)
        let local = try await library.catalogDetail(id: id, allowTMDB: true, service: service)
        #expect(local.online == .matched && local.title == "Silent Harbor" && local.posterSource == .sidecar)
        #expect(!transport.requests.isEmpty && !transport.requests.contains(where: { $0.isImage || $0.service != .tmdb }))
        try fm.removeItem(at: poster)
        try Data("<movie><title>Silent Harbor</title><year>2014</year></movie>".utf8).write(to: root.appendingPathComponent("movie.nfo"))
        let fetched = try await library.catalogDetail(id: id, allowTMDB: true, service: service)
        #expect(fetched.usedNFO && fetched.poster != nil && fetched.posterSource == .tmdb)
        #expect(transport.requests.allSatisfy { $0.service == .tmdb && !$0.url.absoluteString.contains("Private-Mount") })
    }

    @Test func scopedMetadataCannotUseParentOrRedirectedSidecarsAndDTDIsRefused() async throws {
        let home = try ArtworkTestSupport.scratchFolder("boundary"); defer { try? fm.removeItem(at: home) }
        let root = try directory(home, "Season 01")
        let url = try film(root, "Night.Shift.S01E01.mkv")
        let separate = home.appendingPathComponent("tvshow.nfo")
        try Data("<tvshow><title>Other Library</title><year>1999</year></tvshow>".utf8).write(to: separate)
        try fm.createSymbolicLink(at: root.appendingPathComponent("tvshow.nfo"), withDestinationURL: separate)
        let picture = home.appendingPathComponent("outside.png")
        try ArtworkTestSupport.png(width: 100, height: 140).write(to: picture)
        try fm.createSymbolicLink(at: root.appendingPathComponent("poster.png"), withDestinationURL: picture)
        let info = try await CatalogArtwork.resolve(id: 1, url: url, root: root)
        #expect(!info.usedNFO && info.title != "Other Library" && info.poster == nil)
        for enc in [String.Encoding.utf8, .utf16, .utf32] {
            let inertDTD = try #require("<?xml version=\"1.0\"?><!DOCTYPE movie><movie><title>Not admitted</title></movie>".data(using: enc))
            #expect(NFOReader.parse(data: inertDTD) == nil)
            let xmlEncoding = enc == .utf8 ? "UTF-8" : (enc == .utf16 ? "UTF-16" : "UTF-32")
            let clean = "<?xml version=\"1.0\" encoding=\"\(xmlEncoding)\"?><movie><title>Clean</title></movie>"
            #expect(NFOReader.parse(data: try #require(clean.data(using: enc)))?.title == "Clean", "\(xmlEncoding)")
        }
    }
}
