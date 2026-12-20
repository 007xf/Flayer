import Foundation
import Testing
@testable import Flayer

@MainActor @Suite("Offline library identity", .serialized, .timeLimit(.minutes(2)), OfflineDiskIsolation())
struct FinAOfflineIdentityTests {
    private typealias Fixture = OfflinePlaybackCoordinatorTests
    private let base = URL(string: "https://episodes.invalid/series/")!

    private func drivePage() throws -> DriveTitleDetailSource.Output {
        let entries = (1...4).map { n in
            let name = "S01E0\(n).mp4"
            return NetworkShareEntry(url: base.appendingPathComponent(name), name: name, kind: .media, size: 1_000_000, modified: nil)
        }
        let output = try #require(DriveTitleDetailSource.make(.init(
            driveName: "NAS", folderNames: ["星环战记"], entries: entries, clicked: entries[0], // l10n-ignore
            stableURL: { $0.url }, watch: { _ in nil })))
        try #require(output.local.kind == .series && output.local.files.count == 4)
        try #require(output.local.files.allSatisfy { $0.id < 0 })
        return output
    }

    private func isolated(_ body: @MainActor (FlayerWebDAVServer) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: folder)
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
                try await body(FlayerWebDAVServer(name: "时轨之门", baseURL: base, userName: "")) // l10n-ignore
            }
        }
    }

    // Rebuild the session, database connection and store on the same isolated application root.
    // No fixture page, prebuilt offline service, default URLSession, OS notifications or external player.
    private func withSession(_ server: FlayerWebDAVServer, history: Bool,
                             _ body: @MainActor (FlayerSession) async throws -> Void) async throws {
        let p = FlayerStorageLocations.applicationSupport
        try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        let prefs = FlayerPreferencesStore(fileURL: p.appendingPathComponent("preferences.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = history
        prefs.value.vodEnabled = true
        prefs.setLocalFeature(.offlinePrefetch, enabled: true)
        prefs.value.webDAVServers = [server]
        try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        prefs.offlineWebDAVConfiguration = {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [Fixture.MemoryClip.self]
            return cfg
        }
        try await FlayerPreferencesStore.$scopedStore.withValue(prefs) {
            let library = MediaLibrary(databaseURL: p.appendingPathComponent("library.sqlite"), drives: Fixture.NoDrives())
            let playlist = PlaylistStore(fileURL: p.appendingPathComponent("queue.json"), preferences: nil, persistHistory: history)
            var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                          persistHistory: history, playbackRangeStorageURL: nil)
            config.displayCapabilityOverride = .sdr; config.similarFiles = .selected; config.autoReuseTranscripts = false
            let c = PlaybackCoordinator(configuration: config, playlist: playlist, library: library, installsCommandRuntime: true)
            c.drives = Fixture.NoDrives(); c.avEngine.muted = true
            c.scriptedEngineOpen = { _, source in #expect(OfflinePlaybackSelection.isManagedBackingPath(source.url)) }
            let session = FlayerSession(controller: c)
            session.attachedPreferences = prefs
            Fixture.isolateEffects(session, preferences: prefs)
            do { try await body(session) }
            catch { await c.shutdown(); library.close(); throw error }
            await c.shutdown(); library.close()
        }
    }

    private func fetch(_ title: TitleDetailLocal, in session: FlayerSession) async throws -> Set<OfflineEpisodeIdentity> {
        session.rememberOfflineSeries(title)
        let offline = try #require(session.offlineIfLoaded)
        let backend = OfflinePrefetchPopoverLive.backend(controller: offline, title: title, target: title.files[0])
        let loaded = await backend.load()
        guard case .ready = loaded else {
            Issue.record("Prefetch popover cannot open: \(loaded)")
            throw OfflineEpisodeError.unsupported
        }
        try await backend.setPolicy(.init(nextCount: 2))
        backend.retain()
        await offline.waitForItemChange()
        let job = try #require(offline.job)
        #expect(job.firstReason == nil)
        #expect(job.done == 2 && !job.isRunning)
        let stored = try await offline.snapshot().inventory
        try #require(stored.count == 2)
        #expect(stored.allSatisfy { $0.isPlayable && $0.identity.mediaID > 0 })
        let ids = Set(stored.map(\.identity))
        for file in title.files[1...2] {
            let row = try #require(session.controller.library.item(for: file.url))
            #expect(ids.contains { $0.mediaID == row.id && $0.locator == offlineHash(file.url.absoluteString) })
        }
        return ids
    }

    private func playFromPage(_ output: DriveTitleDetailSource.Output, in session: FlayerSession) async throws {
        let file = output.local.files[1]
        var remote = false
        let drive = DriveDetailBinding(output: output, historyOn: { false }, playQueue: { _, _, _ in remote = true })
        let model = TitleDetailModel(drive: drive)
        await TitleDetailOfflinePlay.play(file.playFromStartRequest, model: model, session: session)?.value
        #expect(!remote)
        #expect(session.controller.currentOfflineFavoriteState != nil)
        #expect(session.controller.originalSource?.url == file.url)
    }

    @Test func l1DriveWithHistoryOffResolvesOnlyThePlanAndReopensByURL() async throws {
        try await isolated { server in
            var saved = Set<OfflineEpisodeIdentity>()
            try await withSession(server, history: false) { session in
                let title = try drivePage().local
                let db = try #require(session.controller.library.database)
                let first = title.files[0], next = title.files[1], offline = session.offline
                let prefs = try #require(session.attachedPreferences)
                #expect(OfflinePrefetchPopoverRules.isOffered(preferences: prefs.value, kind: title.kind, episodeURL: first.url))
                #expect(await offline.playableCopy(forURL: next.url, mediaID: next.id) == nil)
                #expect(await offline.storedCount(for: title, playing: first.url) == 0)
                let popover = OfflinePrefetchPopoverLive.backend(controller: offline, title: title, target: first)
                let initial = await popover.load()
                #expect(initial == .ready(policy: .init(), stored: 0))
                session.rememberOfflineSeries(title)
                offline.itemChanged(url: first.url)
                await offline.waitForItemChange()
                #expect(offline.job == nil)
                #expect(!offline.hasService && !offline.cacheFolderExists)
                #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 0)
                saved = try await fetch(title, in: session)
                #expect(session.controller.library.item(for: first.url) == nil)
                #expect(session.controller.library.item(for: title.files[3].url) == nil)
                #expect(try db.scalarInt("SELECT COUNT(*) FROM history") == 0)
                #expect(try db.scalarInt("SELECT COUNT(*) FROM media WHERE last_played IS NOT NULL OR play_count > 0") == 0)
            }
            try await withSession(server, history: false) { session in
                let output = try drivePage(), title = output.local, file = title.files[1]
                let offline = session.offline
                #expect(await offline.storedCount(for: title, playing: file.url) == 2)
                let popover = OfflinePrefetchPopoverLive.backend(controller: offline, title: title, target: file)
                #expect(await popover.load() == .ready(policy: .init(nextCount: 2), stored: 2))
                let copy = await offline.playableCopy(forURL: file.url, mediaID: file.id)
                let id = try #require(copy?.identity)
                #expect(saved.contains(id))
                try await offline.setPolicy(.init(nextCount: 0), for: title, playing: file.url)
                try await playFromPage(output, in: session)
                let db = try #require(session.controller.library.database)
                #expect(try db.scalarInt("SELECT COUNT(*) FROM history") == 0)
            }
        }
    }

    @Test func l1LibraryCurrentWithUnseenFollowingEpisodes() async throws {
        try await isolated { server in
            try await withSession(server, history: true) { session in
                let page = try drivePage().local
                let db = try #require(session.controller.library.database)
                try db.run("INSERT INTO media(path,title,kind,container,date_added) VALUES(?,'E01','url','mp4',1)",
                           [.text(page.files[0].url.absoluteString)])
                let current = TitleDetailFile(id: db.lastInsertRowID, url: page.files[0].url, title: "E01", season: 1, episode: 1)
                let mixed = TitleDetailLocal(titleKey: page.titleKey, displayTitle: page.displayTitle, kind: .series,
                                             files: [current] + page.files.dropFirst(), preferredFileID: current.id)
                _ = try await fetch(mixed, in: session)
                #expect(try db.scalarInt("SELECT count(*) FROM history") == 0)
                #expect(try db.scalarInt("SELECT count(*) FROM media") == 3)
            }
        }
    }

    @Test func l2ClearDuringTransferDoesNotOrphanThePendingEpisode() async throws {
        try await isolated { server in
            try await withSession(server, history: false) { session in
                let prefs = try #require(session.attachedPreferences)
                let gate = Fixture.FirstLookup()
                defer { gate.release() }
                prefs.offlineWebDAVConfiguration = {
                    gate.beforeConfiguration()
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.protocolClasses = [Fixture.MemoryClip.self]
                    return cfg
                }
                let page = try drivePage().local, offline = session.offline
                let current = page.files[0], next = page.files[1]
                try await offline.setPolicy(.init(nextCount: 1), for: page, playing: current.url)
                offline.retain(title: page, playing: current.url)
                let deadline = ContinuousClock.now.advanced(by: .seconds(6))
                while !gate.started && ContinuousClock.now < deadline { try Task.checkCancellation(); await Task.yield() }
                try #require(gate.started)
                let row = try #require(session.controller.library.item(for: next.url))
                try #require(session.home.clearPlayHistory().didCommit)
                gate.release()
                await offline.waitForItemChange()
                #expect(!gate.timedOut)
                let copy = await offline.playableCopy(forURL: next.url, mediaID: next.id)
                #expect(copy?.identity.mediaID == row.id)
                #expect(session.controller.library.item(id: row.id)?.url == next.url)
                #expect(session.controller.library.item(for: page.files[2].url) == nil)
            }
        }
    }

    @Test func l1RejectsUntrustedPageIDsAndRevokedGrantsWithoutIndexing() async throws {
        try await isolated { server in
            try await withSession(server, history: false) { session in
                let title = try drivePage().local, first = title.files[0], offline = session.offline
                let fake = TitleDetailFile(id: -3, url: first.url, title: first.title, season: 1, episode: 1)
                let invalid = OfflinePrefetchPopoverLive.backend(controller: offline, title: title, target: fake)
                guard case .unsupported = await invalid.load() else { Issue.record("Invalid page ID accepted"); return }
                let prefs = try #require(session.attachedPreferences)
                try prefs.setOfflineExportPermission(.playbackOnly, for: server)
                let revoked = OfflinePrefetchPopoverLive.backend(controller: offline, title: title, target: first)
                #expect(await revoked.load() == .notAllowed)
                revoked.retain()
                #expect(offline.job == nil && !offline.hasService)
                let db = try #require(session.controller.library.database)
                #expect(try db.scalarInt("SELECT count(*) FROM media") == 0)
            }
        }
    }

    @Test func l2ClearingWhileTheStoreIsOpenChecksTheLocatorNotJustTheRowID() async throws {
        try await isolated { server in
            try await withSession(server, history: false) { session in
                let library = session.controller.library, db = try #require(library.database)
                let output = try drivePage()
                _ = try await fetch(output.local, in: session)
                let changed = try #require(library.item(for: output.local.files[2].url))
                try db.run("UPDATE media SET path = ? WHERE id = ?", [.text(base.appendingPathComponent("changed.mp4").absoluteString),
                                                                      .integer(changed.id)])
                try #require(session.home.clearPlayHistory().didCommit)
                #expect(library.item(id: changed.id) == nil)
                #expect(try db.scalarInt("SELECT count(*) FROM media") == 1)
                let offline = session.offline, file = output.local.files[1]
                try await offline.setPolicy(.init(nextCount: 0), for: output.local, playing: file.url)
                #expect(await offline.storedCount(for: output.local, playing: file.url) == 1)
                try await playFromPage(output, in: session)
            }
        }
    }

    @Test func l2ClearingHistoryBeforeTheStoreOpensKeepsOnlyStoredIdentities() async throws {
        try await isolated { server in
            var saved = Set<OfflineEpisodeIdentity>()
            try await withSession(server, history: true) { session in
                let page = try drivePage().local
                let db = try #require(session.controller.library.database)
                var rows: [TitleDetailFile] = []
                for (i, file) in page.files.enumerated() {
                    try db.run("INSERT INTO media(path,title,kind,container,date_added) VALUES(?,?,'url','mp4',1)",
                               [.text(file.url.absoluteString), .text(file.title)])
                    rows.append(.init(id: db.lastInsertRowID, url: file.url, title: file.title, season: 1, episode: i + 1))
                }
                let title = TitleDetailLocal(titleKey: page.titleKey, displayTitle: page.displayTitle, kind: .series,
                                             files: rows, preferredFileID: rows[0].id)
                saved = try await fetch(title, in: session)
                let id = try #require(saved.first)
                try await session.offline.service().setPinned(true, identity: id)
                try db.run("UPDATE media SET play_count=2, watched=1, last_played=1, resume_position=8")
            }
            try await withSession(server, history: true) { session in
                let library = session.controller.library, db = try #require(library.database)
                #expect(session.offlineIfLoaded == nil)
                try #require(session.home.clearPlayHistory().didCommit)
                #expect(try db.scalarInt("SELECT count(*) FROM media") == 2)
                #expect(try db.scalarInt("SELECT count(*) FROM media WHERE last_played IS NOT NULL OR play_count>0 OR watched>0 OR resume_position>0") == 0)
                for id in saved { try #require(library.item(id: id.mediaID) != nil) }
                let output = try drivePage()
                try await playFromPage(output, in: session)
                let fetched = try await fetch(output.local, in: session)
                #expect(fetched == saved)
            }
        }
    }
}
