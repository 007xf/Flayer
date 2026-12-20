import AVFoundation
import AVKit
import Foundation
import Testing
@testable import Flayer

@MainActor @Suite("Offline episode coordinator integration", .serialized, .timeLimit(.minutes(2)), OfflineDiskIsolation())
struct OfflinePlaybackCoordinatorTests {
    nonisolated private static let movie = Data(base64Encoded: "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")!
    private static let subtitle = Data("1\n00:00:00,000 --> 00:00:28,000\nOffline fixture caption\n".utf8)
    nonisolated private static let tag = "\"retained32\""

    final class MemoryClip: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if let url = request.url, url.host == "episodes.invalid", request.httpMethod == "PROPFIND" {
                let xml = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>\(url.path)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(OfflinePlaybackCoordinatorTests.movie.count)</D:getcontentlength><D:getetag>\(OfflinePlaybackCoordinatorTests.tag)</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
                let response = HTTPURLResponse(url: url, statusCode: 207, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/xml"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(xml.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            guard let url = request.url, url.host == "episodes.invalid", request.httpMethod == "GET" else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            let bytes = OfflinePlaybackCoordinatorTests.movie
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "video/mp4", "Content-Length": String(bytes.count), "ETag": OfflinePlaybackCoordinatorTests.tag
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    struct StoredSeries {
        let session: FlayerSession, prefs: FlayerPreferencesStore, service: OfflineEpisodeService
        let rows: [OfflineEpisodeRef], identities: [OfflineEpisodeIdentity]
    }

    @MainActor private final class SilentNotifier: VodFollowNotifying {
        var onNotificationOpened: (@MainActor (VodFollowEvent.ID) -> Void)?
        func authorization() async -> VodFollowNotificationAuthorization { .denied }
        func requestAuthorization() async throws -> VodFollowNotificationAuthorization { .denied }
        func post(_ event: VodFollowEvent, title: String) async throws { Issue.record("Unexpected notification") }
    }

    /// A forged page ID must fail before even constructing the version request.
    static func expectLocalRejection(_ preferences: FlayerPreferencesStore) {
        preferences.offlineWebDAVConfiguration = {
            Issue.record("Rejected identity reached WebDAV")
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MemoryClip.self]
            return config
        }
    }

    static func isolateEffects(_ session: FlayerSession, preferences: FlayerPreferencesStore) {
        let system = FakeHandoffSystem()
        let targets = HandoffTargets(system: system, cloudHelperInstalled: { false }, prefersCloudByLanguage: { false })
        session.handoff = HandoffCoordinator(system: system, targets: targets, preferences: preferences)
        session.followNotifier = SilentNotifier()
    }

    // Only the remote bytes are fixtures. The root, layout, session, library and coordinator are the shipped ones.
    // For callback tests keep a separate playback store so a layout failure cannot mask an ordering failure.
    func withStoredSeries(defaultLayout: Bool,
                                  _ body: @MainActor (StoredSeries) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: folder)
        try await FlayerUITestEnvironment.$renderRoot.withValue(root) {
            let p = defaultLayout ? FlayerStorageLocations.applicationSupport : folder
            try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
            let prefs = FlayerPreferencesStore(fileURL: p.appendingPathComponent("preferences.json"),
                                               mediaServerTokens: MemoryMediaServerTokenStore())
            prefs.value.vodEnabled = true
            prefs.setLocalFeature(.offlinePrefetch, enabled: true)
            let library = MediaLibrary(databaseURL: p.appendingPathComponent("library.sqlite"), drives: NoDrives())
            let playlist = PlaylistStore(fileURL: p.appendingPathComponent("queue.json"), preferences: nil, persistHistory: true)
            var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                          persistHistory: true, playbackRangeStorageURL: nil)
            config.displayCapabilityOverride = .sdr; config.similarFiles = .selected; config.autoReuseTranscripts = false
            let c = PlaybackCoordinator(configuration: config, playlist: playlist, library: library, installsCommandRuntime: true)
            c.drives = NoDrives(); c.avEngine.muted = true
            let session = FlayerSession(controller: c)
            session.attachedPreferences = prefs
            Self.isolateEffects(session, preferences: prefs)
            do {
                let db = try #require(library.database)
                let base = URL(string: "https://episodes.invalid/series/")!
                let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: base, permission: .clearPersonalFileExport,
                    version: { _ in try .init(bytes: Self.movie.count, strongETag: Self.tag) },
                    authorization: { _ in nil }, configuration: {
                        let cfg = URLSessionConfiguration.ephemeral
                        cfg.protocolClasses = [MemoryClip.self]
                        return cfg
                    })
                var rows: [OfflineEpisodeRef] = []
                for n in 1...3 {
                    let url = base.appendingPathComponent("S01E0\(n).mp4")
                    try db.run("INSERT INTO media(path,title,kind,container,duration,resume_position,date_added) VALUES(?,?,'url','mp4',32,8,?)",
                               [.text(url.absoluteString), .text("星环战记 E0\(n)"), .real(1)]) // l10n-ignore
                    rows.append(.init(mediaID: db.lastInsertRowID, url: url))
                }
                let ids = try rows.map { try OfflineEpisodeService.identity($0, source: source) }
                let store: OfflineEpisodeService
                if defaultLayout {
                    #expect(!session.offline.cacheFolderExists)
                    store = try session.offline.service()
                    #expect(session.offline.cacheFolderExists)
                } else {
                    store = try OfflineEpisodeService(cacheParent: p)
                }
                try await store.setPolicy(.init(nextCount: 2), for: "series", source: source)
                let saved = try await store.retainNext(titleKey: "series", after: rows[0].mediaID, ordered: rows, source: source)
                try #require(saved == [.ready(ids[1]), .ready(ids[2])])
                try await body(.init(session: session, prefs: prefs, service: store, rows: rows, identities: ids))
                await c.shutdown(); library.close()
            } catch {
                await c.shutdown(); library.close()
                throw error
            }
        }
    }

    private func waitForState(_ phase: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition(), ContinuousClock.now < deadline { try Task.checkCancellation(); await Task.yield() }
        try #require(condition(), "Missing playback phase: \(phase)")
    }

    // Hold the first version lookup outside the service actor, even while the task
    // is being cancelled. No timer drives the order; the deadline only guards a failed test.
    final class FirstLookup: @unchecked Sendable {
        private let lock = NSLock(), resume = DispatchSemaphore(value: 0)
        private var entered = false, expired = false
        var started: Bool { lock.withLock { entered } }
        var timedOut: Bool { lock.withLock { expired } }
        func release() { resume.signal() }
        func beforeConfiguration() {
            let first = lock.withLock {
                guard !entered else { return false }
                entered = true
                return true
            }
            if first && resume.wait(timeout: .now() + 6) == .timedOut { lock.withLock { expired = true } }
        }
    }

    func grantSeries(_ f: StoredSeries, hold: FirstLookup? = nil) throws -> TitleDetailLocal {
        let base = f.rows[0].url.deletingLastPathComponent()
        f.prefs.offlineWebDAVConfiguration = {
            hold?.beforeConfiguration()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [MemoryClip.self]
            return cfg
        }
        let server = FlayerWebDAVServer(name: "时轨之门", baseURL: base, userName: "") // l10n-ignore
        f.prefs.value.webDAVServers = [server]
        try f.prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        let files = (1...4).map { n in
            TitleDetailFile(id: Int64(n), url: base.appendingPathComponent("S01E0\(n).mp4"),
                            title: "E0\(n)", season: 1, episode: n)
        }
        return TitleDetailLocal(titleKey: "series", displayTitle: "星环战记", kind: .series, files: files, preferredFileID: 1) // l10n-ignore
    }

    @Test func be3NewestOpenWaitsOutCancellingPrefetch() async throws {
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await withStoredSeries(defaultLayout: false) { f in
                let gate = FirstLookup()
                defer { gate.release() }
                let title = try grantSeries(f, hold: gate)
                f.session.rememberOfflineSeries(title)
                let offline = try #require(f.session.offlineIfLoaded)
                let service = try offline.service()
                try await offline.setPolicy(.init(nextCount: 1), for: title, playing: title.files[0].url)
                f.session.controller.scriptedEngineOpen = { _, _ in }
                offline.retain(title: title, playing: title.files[0].url)
                try await waitForState("first version lookup") { gate.started }
                let old = try #require(offline.job?.id)
                try #require(await service.summary().activeJobID == old)
                try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .mpv)
                try await waitForState("second episode published") { offline.job?.id != old }
                let middle = offline.job?.id
                try await f.session.openOfflineEpisode(f.identities[2], using: f.service, autoplay: false, enginePreference: .mpv)
                if let middle {
                    try await waitForState("third episode published") { offline.job?.id != middle }
                }
                #expect(await service.summary().activeJobID == old)
                #expect(!offline.busyTitleKeys.contains(title.titleKey))
                gate.release()
                await offline.waitForItemChange()
                #expect(!gate.timedOut)
                #expect(!offline.busyTitleKeys.contains(title.titleKey))
                let stored = await service.inventory()
                #expect(stored.map(\.identity.mediaID) == [title.files[3].id])
                let job = try #require(offline.job)
                #expect(job.done == 1 && !job.isRunning && job.firstReason == nil)
            }
        }
    }

    @Test(arguments: ["srt", "vtt"])
    func be3OnlyCurrentSelectedExternalCaptionSuppliesSiblings(_ ext: String) async throws {
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await withStoredSeries(defaultLayout: false) { f in
                let title = try grantSeries(f)
                let c = f.session.controller, offline = f.session.offline
                let store = try offline.service()
                let folder = c.library.databaseURL.deletingLastPathComponent().appendingPathComponent("sidecars")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let chosen = folder.appendingPathComponent("星环战记.S01E02.zh.\(ext)") // l10n-ignore
                let next = folder.appendingPathComponent("星环战记.S01E03.zh.\(ext)") // l10n-ignore
                let cue = ext == "srt" ? "1\n00:00:00,000 --> 00:00:28,000\n" : "WEBVTT\n\n00:00:00.000 --> 00:00:28.000\n"
                let sibling = Data((cue + "E03\n").utf8)
                try Data((cue + "E02\n").utf8).write(to: chosen)
                try sibling.write(to: next)

                @MainActor func fetched(_ page: TitleDetailLocal) async throws -> Data? {
                    let current = page.files[1].url, target = page.files[2]
                    let source = try offline.grant(for: current).source
                    try await offline.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: page, playing: current)
                    offline.retain(title: page, playing: current)
                    await offline.waitForItemChange()
                    let job = try #require(offline.job)
                    try #require(job.done == 1 && job.firstReason == nil)
                    let identity = try OfflineEpisodeService.identity(.init(mediaID: target.id, url: target.url), source: source)
                    let lease = try await store.lease(identity)
                    let data = try lease.subtitleURL.map { try Data(contentsOf: $0) }
                    await store.release(lease.id)
                    return data
                }

                try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .mpv)
                f.session.ui.manualSubtitle = chosen.path
                #expect(try await fetched(title) == nil, "Text displayed on the screen is not a selected file")
                f.session.ui.manualSubtitle = nil
                try await c.addExternalTrack(chosen, kind: .subtitle)
                try await waitForState("selection of the external file") {
                    guard let id = c.model.selectedTracks[.subtitle] else { return false }
                    return c.aiSubtitleFile(for: id)?.lastPathComponent == chosen.lastPathComponent
                }
                #expect(try await fetched(title) == sibling)
                let otherFiles = title.files.map { file in
                    TitleDetailFile(id: file.id + 10, url: file.url.deletingLastPathComponent().appendingPathComponent("other")
                        .appendingPathComponent(file.url.lastPathComponent), title: file.title, season: file.season, episode: file.episode)
                }
                let other = TitleDetailLocal(titleKey: "other", displayTitle: "晴空物语", kind: .series, files: otherFiles) // l10n-ignore
                #expect(try await fetched(other) == nil)
                c.select(track: nil, kind: .subtitle)
                try await waitForState("subtitles disabled") { c.model.selectedTracks[.subtitle] == nil }
                #expect(try await fetched(title) == nil)
                try await f.session.openOfflineEpisode(f.identities[2], using: f.service, autoplay: false, enginePreference: .mpv)
                #expect(try await fetched(title) == nil)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func be4OpenWithoutPrefetchDisplacesOnlyAutomaticWaiter(_ manual: Bool, _ local: Bool) async throws {
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await withStoredSeries(defaultLayout: false) { f in
                let gate = FirstLookup()
                defer { gate.release() }
                let page = try grantSeries(f, hold: gate)
                // E03 belongs to a second remembered title, with no policy. E04 belongs to the first.
                let title = TitleDetailLocal(titleKey: page.titleKey, displayTitle: page.displayTitle, kind: .series,
                                             files: [page.files[0], page.files[1], page.files[3]], preferredFileID: 1)
                let other = TitleDetailLocal(titleKey: "other", displayTitle: "晴空物语", kind: .series, // l10n-ignore
                                             files: [page.files[2]], preferredFileID: page.files[2].id)
                if !manual { f.session.rememberOfflineSeries(title) }
                f.session.rememberOfflineSeries(other)
                let c = f.session.controller, offline = f.session.offline
                let service = try offline.service()
                try await offline.setPolicy(.init(nextCount: 1), for: title, playing: title.files[0].url)
                c.scriptedEngineOpen = { _, _ in }
                offline.retain(title: title, playing: title.files[0].url)
                try await waitForState("first version lookup") { gate.started }
                let old = try #require(offline.job?.id)
                try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .mpv)
                if manual { offline.retain(title: title, playing: title.files[1].url) }
                try await waitForState("queued replacement") { offline.job?.id != old }
                if local {
                    let movie = c.library.databaseURL.deletingLastPathComponent().appendingPathComponent("local.mp4")
                    try Self.movie.write(to: movie)
                    try await c.open(.init(source: .files([movie]), autoplay: false, enginePreference: .mpv))
                } else {
                    try await f.session.openOfflineEpisode(f.identities[2], using: f.service, autoplay: false, enginePreference: .mpv)
                }
                try #require(await service.summary().activeJobID == old)
                gate.release()
                await offline.waitForItemChange()
                #expect(!gate.timedOut)
                let stored = await service.inventory()
                let expected: [Int64] = manual ? [page.files[3].id] : []
                #expect(stored.map(\.identity.mediaID) == expected)
                let job = try #require(offline.job)
                #expect(job.selected == expected.count && job.done == expected.count)
                #expect(!job.isRunning && job.firstReason == nil)
            }
        }
    }

    @Test func be4WaitingPrefetchUsesCaptionSelectedWhileDraining() async throws {
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await withStoredSeries(defaultLayout: false) { f in
                let gate = FirstLookup()
                defer { gate.release() }
                let title = try grantSeries(f, hold: gate)
                f.session.rememberOfflineSeries(title)
                let c = f.session.controller, offline = f.session.offline
                let service = try offline.service()
                let folder = c.library.databaseURL.deletingLastPathComponent()
                let chosen = folder.appendingPathComponent("星环战记.S01E02.zh.srt") // l10n-ignore
                let next = folder.appendingPathComponent("星环战记.S01E03.zh.srt") // l10n-ignore
                let sibling = Self.subtitle + Data("E03\n".utf8)
                try Self.subtitle.write(to: chosen)
                try sibling.write(to: next)
                try await offline.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: title, playing: title.files[0].url)
                offline.retain(title: title, playing: title.files[0].url)
                try await waitForState("first version lookup") { gate.started }
                let old = try #require(offline.job?.id)
                try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .mpv)
                try await waitForState("queued replacement") { offline.job?.id != old }
                try await c.addExternalTrack(chosen, kind: .subtitle)
                try await waitForState("late subtitle selection") {
                    guard let id = c.model.selectedTracks[.subtitle] else { return false }
                    return c.aiSubtitleFile(for: id)?.lastPathComponent == chosen.lastPathComponent
                }
                try #require(await service.summary().activeJobID == old)
                gate.release()
                await offline.waitForItemChange()
                #expect(!gate.timedOut)
                let source = try offline.grant(for: f.rows[1].url).source
                let lease = try await service.lease(OfflineEpisodeService.identity(f.rows[2], source: source))
                await service.release(lease.id)
                let fetched = try lease.subtitleURL.map { try Data(contentsOf: $0) }
                #expect(fetched == sibling)
            }
        }
    }

    @Test(arguments: [false, true])
    func be4StoredCaptionPreservesSuccessorUntilExplicitChoice(_ chooseOther: Bool) async throws {
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await withStoredSeries(defaultLayout: true) { f in
                let title = try grantSeries(f)
                let c = f.session.controller, offline = f.session.offline
                let folder = c.library.databaseURL.deletingLastPathComponent()
                let files = (1...3).map { folder.appendingPathComponent("星环战记.S01E0\($0).zh.srt") } // l10n-ignore
                for (i, url) in files.enumerated() { try (Self.subtitle + Data("E0\(i + 1)\n".utf8)).write(to: url) }
                let source = try offline.grant(for: f.rows[0].url).source
                let ids = try f.rows.map { try OfflineEpisodeService.identity($0, source: source) }
                try await offline.setPolicy(.init(nextCount: 2, includeSelectedCaptions: true), for: title, playing: f.rows[0].url)
                let saved = try await f.service.retainNext(in: title, playing: f.rows[0].url, source: source,
                                                          selectedLocalCaptions: [f.rows[0].mediaID: files[0]])
                try #require(saved == [.ready(ids[1]), .ready(ids[2])])
                let before = try await f.service.lease(ids[2])
                await f.service.release(before.id)
                let caption = try #require(before.subtitleURL)
                let bytes = try Data(contentsOf: files[2])
                let initial = try Data(contentsOf: caption)
                try #require(initial == bytes)

                try await offline.setPolicy(.init(nextCount: 1, includeSelectedCaptions: true), for: title, playing: f.rows[1].url)
                f.session.rememberOfflineSeries(title)
                try await f.session.openOfflineEpisode(ids[1], using: f.service, autoplay: false, enginePreference: .mpv)
                try await waitForState("selected stored sidecar") {
                    guard let id = c.model.selectedTracks[.subtitle] else { return false }
                    return c.aiSubtitleFile(for: id)?.lastPathComponent == "caption.srt"
                }
                await offline.waitForItemChange()
                let job = try #require(offline.job)
                try #require(job.done == 1 && job.firstReason == nil)
                let after = try await f.service.lease(ids[2])
                await f.service.release(after.id)
                #expect(after.mediaURL == before.mediaURL)
                #expect(after.subtitleURL == caption)
                let preserved = try after.subtitleURL.map { try Data(contentsOf: $0) }
                #expect(preserved == bytes)

                if chooseOther {
                    // An unrelated user file with the same basename is not the store's own selection.
                    let other = folder.appendingPathComponent("caption.srt")
                    try Self.subtitle.write(to: other)
                    try await c.addExternalTrack(other, kind: .subtitle)
                    let path = other.resolvingSymlinksInPath().path
                    try await waitForState("selected another caption") {
                        guard let id = c.model.selectedTracks[.subtitle] else { return false }
                        return c.aiSubtitleFile(for: id)?.resolvingSymlinksInPath().path == path
                    }
                } else {
                    c.select(track: nil, kind: .subtitle)
                    try await waitForState("subtitles disabled") { c.model.selectedTracks[.subtitle] == nil }
                }
                offline.retain(title: title, playing: f.rows[1].url)
                await offline.waitForItemChange()
                let changed = try await f.service.lease(ids[2])
                await f.service.release(changed.id)
                #expect(changed.subtitleURL == nil)
            }
        }
    }

    @Test func be2DefaultControllerPlaysStoredEpisodeAndUpdatesOriginalHistory() async throws {
        try await withStoredSeries(defaultLayout: true) { f in
            let c = f.session.controller, id = f.identities[1], url = f.rows[1].url
            let probe = try await f.service.lease(id)
            await f.service.release(probe.id)
            let storedParent = probe.mediaURL.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            let libraryParent = c.library.databaseURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            #expect(storedParent == libraryParent, "The shipped controller store and library must share their parent")
            try await f.session.openOfflineEpisode(id, using: f.service, autoplay: false, startTime: 12, enginePreference: .mpv)
            try await waitForState("mpv start at 12s") { c.model.media?.sourceURL == url && (c.model.duration ?? 0) > 31 && abs(c.model.position - 12) < 1.6 }
            c.flushResumePosition()
            let db = try #require(c.library.database)
            #expect(abs((c.library.item(id: id.mediaID)?.resumePosition ?? -99) - 12) < 1.6)
            #expect(try db.scalarInt("SELECT count(*) FROM history WHERE media_id=? AND path=?",
                                     [.integer(id.mediaID), .text(url.absoluteString)]) == 1)
            #expect(try db.scalarInt("SELECT count(*) FROM media") == 3)
        }
    }

    @Test func be2SessionPrefetchesOnlyOnNewSuccessfulOpen() async throws {
        try await withStoredSeries(defaultLayout: false) { f in
            let c = f.session.controller, row = f.rows[1]
            let server = FlayerWebDAVServer(name: "时轨之门", baseURL: row.url.deletingLastPathComponent(), userName: "") // l10n-ignore
            f.prefs.value.webDAVServers = [server]
            try f.prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
            // Reject the next row at local preflight. No request or credential lookup can follow.
            Self.expectLocalRejection(f.prefs)
            let title = TitleDetailLocal(titleKey: "series", displayTitle: "星环战记", kind: .series, files: [ // l10n-ignore
                .init(id: row.mediaID, url: row.url, title: "E02", season: 1, episode: 2),
                .init(id: -3, url: f.rows[2].url, title: "E03", season: 1, episode: 3)
            ], preferredFileID: row.mediaID)
            f.session.rememberOfflineSeries(title)
            let offline = try #require(f.session.offlineIfLoaded)
            try await offline.setPolicy(.init(nextCount: 1), for: title, playing: row.url)
            c.scriptedEngineOpen = { _, _ in }
            try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .mpv)
            await offline.waitForItemChange()
            let first = try #require(offline.job)
            #expect(first.selected == 1 && first.done == 1 && first.skipped == [.unsupported])
            try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .avfoundation)
            await offline.waitForItemChange()
            #expect(offline.job?.id == first.id)
            c.scriptedEngineOpen = { _, _ in throw OfflineEpisodeError.corruptAsset }
            do {
                try await f.session.openOfflineEpisode(f.identities[2], using: f.service, autoplay: false, enginePreference: .mpv)
                Issue.record("failed open reported success")
            } catch {}
            await offline.waitForItemChange()
            #expect(offline.job?.id == first.id)
        }
    }

    @Test func be2SupersededOpenNeverPublishesTheDisplacedEpisode() async throws {
        try await withStoredSeries(defaultLayout: false) { f in
            let c = f.session.controller, gate = Gate()
            let forward = c.onNewItemOpened
            var observed: [URL] = []
            c.onNewItemOpened = { url in observed.append(url); forward?(url) }
            defer { c.onNewItemOpened = forward }
            c.scriptedEngineOpen = { _, _ in await gate.hold() }
            let stale = Task { try await f.session.openOfflineEpisode(f.identities[1], using: f.service,
                                                                      autoplay: false, enginePreference: .mpv) }
            defer { gate.resume(); stale.cancel() }
            try await waitForState("overlapped opening") { gate.reached }
            c.scriptedEngineOpen = { _, _ in }
            try await f.session.openOfflineEpisode(f.identities[2], using: f.service, autoplay: false, enginePreference: .mpv)
            gate.resume()
            if case .success = await stale.result { Issue.record("superseded open was accepted") }
            #expect(observed == [f.rows[2].url])
        }
    }

    @Test func be2FirstSuccessfulRetryAfterFailedOpenPublishesTheAddress() async throws {
        try await withStoredSeries(defaultLayout: false) { f in
            let c = f.session.controller, id = f.identities[1]
            let forward = c.onNewItemOpened
            var observed: [URL] = []
            c.onNewItemOpened = { url in observed.append(url); forward?(url) }
            defer { c.onNewItemOpened = forward }
            c.scriptedEngineOpen = { _, _ in throw OfflineEpisodeError.corruptAsset }
            do {
                try await f.session.openOfflineEpisode(id, using: f.service, autoplay: false, enginePreference: .mpv)
                Issue.record("failed open reported success")
            } catch {}
            #expect(observed.isEmpty)
            try #require(c.originalSource?.url == f.rows[1].url)
            c.scriptedEngineOpen = { _, _ in }
            try await f.session.openOfflineEpisode(id, using: f.service, autoplay: false, enginePreference: .mpv)
            #expect(observed == [f.rows[1].url])
        }
    }

    @Test func be2AVFoundationStallAndRecoveryFollowPlaybackIntent() async throws {
        try await withStoredSeries(defaultLayout: false) { f in
            let c = f.session.controller
            try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .avfoundation)
            try await waitForState("AV paused and ready") { c.avEngine.isReadyForPlayback && c.model.phase == .paused }
            let player = c.avEngine.player
            let item = try #require(player.currentItem)
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            await Task.yield()
            #expect(c.model.phase == .paused)
            c.play()
            try await waitForState("AV playing") { c.model.phase == .playing && player.timeControlStatus == .playing }
            // Transport stopped advancing, but the user did not pause. Deliver the native item event.
            player.pause()
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            try await waitForState("AV stalled") { c.model.phase == .buffering(progress: nil) }
            player.play()
            try await waitForState("AV resumed") { c.model.phase == .playing }
            c.pause()
            try await waitForState("AV paused by user") { c.model.phase == .paused }
            NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item)
            await Task.yield()
            #expect(c.model.phase == .paused)
        }
    }

    @Test func be2StoppedPiPRejectsLateCallbacksForAnotherFilm() async throws {
        try await withStoredSeries(defaultLayout: false) { f in
            let c = f.session.controller
            c.scriptedEngineOpen = { _, _ in }
            try await f.session.openOfflineEpisode(f.identities[1], using: f.service, autoplay: false, enginePreference: .avfoundation)
            let bridge = PlaybackPictureInPictureBridge(owner: c)
            let stale = AVPictureInPictureController(contentSource: .init(playerLayer: AVPlayerLayer(player: c.avEngine.player)))
            bridge.stop()
            try await f.session.openOfflineEpisode(f.identities[2], using: f.service, autoplay: false, enginePreference: .avfoundation)
            try #require(!c.userWantsPlayback)
            bridge.pictureInPictureController(stale, setPlaying: true)
            #expect(!c.userWantsPlayback)
            #expect(!bridge.pictureInPictureControllerTimeRangeForPlayback(stale).isValid)
        }
    }

    struct NoDrives: RemoteDriveResolving {
        func owns(_ url: URL) -> Bool { false }
        func driveID(of url: URL) -> String? { nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource {
            if !source.url.isFileURL { throw OfflineEpisodeError.permissionRequired }
            return source
        }
    }
    private final class Gate {
        var reached = false
        var waiter: CheckedContinuation<Void, Never>?
        func hold() async { reached = true; await withCheckedContinuation { waiter = $0 } }
        func resume() { waiter?.resume(); waiter = nil }
    }
    private struct Fixture {
        let folder: URL, server: LoopbackHTTPServer, store: OfflineEpisodeService
        let controller: PlaybackCoordinator, session: FlayerSession
        let identities: [OfflineEpisodeIdentity], urls: [URL]
        @MainActor var db: SQLiteDatabase { controller.library.database! }
    }
    private func withFixture(_ body: @MainActor (Fixture) async throws -> Void) async throws {
        let p = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-offline-playback-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: p, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: p) }
        let movie = Self.movie, tag = Self.tag
        let server = try LoopbackHTTPServer { _ in .init(headers: ["ETag": tag, "Content-Type":"video/mp4"], body: movie) }
        defer { server.stop() }
        let root = try await server.start().appendingPathComponent("films")
        let dbURL = p.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: dbURL, drives: NoDrives())
        let playlist = PlaylistStore(fileURL: p.appendingPathComponent("queue.json"), preferences: nil, persistHistory: true)
        var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                      persistHistory: true, playbackRangeStorageURL: nil)
        config.displayCapabilityOverride = .sdr; config.similarFiles = .selected; config.autoReuseTranscripts = false
        let c = PlaybackCoordinator(configuration: config, playlist: playlist, library: library, installsCommandRuntime: true)
        c.drives = NoDrives(); c.avEngine.muted = true
        let session = FlayerSession(controller: c)
        let db = try #require(library.database)
        let source = try OfflinePersonalFileSource(id: UUID(), savedDirectory: root, permission: .clearPersonalFileExport,
                                                   version: { _ in try .init(bytes: movie.count, strongETag: tag) })
        let store = try OfflineEpisodeService(cacheParent: p)
        let urls = (1...3).map { root.appendingPathComponent("ep\($0).mp4") }
        var rows: [OfflineEpisodeRef] = [], ids: [OfflineEpisodeIdentity] = []
        for (i,u) in urls.enumerated() {
            try db.run("INSERT INTO media(path,title,kind,container,duration,resume_position,date_added) VALUES(?,?,'url','mp4',32,8,?)",
                       [.text(u.absoluteString),.text("Original episode \(i+1)"),.real(1)])
            let row = OfflineEpisodeRef(mediaID: db.lastInsertRowID, url: u); rows.append(row)
            ids.append(try OfflineEpisodeService.identity(row, source: source))
        }
        let caption = p.appendingPathComponent("chosen.srt"); try Self.subtitle.write(to: caption)
        try await store.setPolicy(.init(nextCount: 2, includeSelectedCaptions: true), for: "show", source: source)
        #expect(try await store.retainNext(titleKey: "show", after: rows[0].mediaID, ordered: rows, source: source,
                                         selectedLocalCaptions: [rows[1].mediaID:caption]) == [.ready(ids[1]), .ready(ids[2])])
        #expect(server.requests.count == 2); server.stop()
        let f = Fixture(folder:p,server:server,store:store,controller:c,session:session,identities:ids,urls:urls)
        do { try await body(f); await c.shutdown(); library.close() }
        catch { await c.shutdown(); library.close(); throw error }
    }
    private func eventually(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<240 { if condition() { return }; try await Task.sleep(for: .milliseconds(25)) }
        try #require(condition(), "condition did not become true")
    }
    private func removable(_ store: OfflineEpisodeService, _ id: OfflineEpisodeIdentity) async throws {
        for _ in 0..<160 {
            do { try await store.remove(id); return }
            catch OfflineEpisodeError.pinnedOrPlaying { try await Task.sleep(for: .milliseconds(15)) }
        }
        try await store.remove(id)
    }
    @Test func originalRowSurvivesRealMPVSubtitlesEngineSwitchAndExit() async throws {
        try await withFixture { f in
            let id=f.identities[1], url=f.urls[1], c=f.controller
            let old = try await f.store.lease(id); let raw=old.mediaURL; await f.store.release(old.id)
            #expect(MediaPersistence.source(MediaSource(url: raw)) == nil)
            #expect(MediaPersistence.resumeSource(MediaSource(url: raw)) == nil)
            try await f.session.openOfflineEpisode(id, using: f.store, autoplay:false, enginePreference:.mpv)
            try await eventually { c.model.media?.sourceURL == url && c.model.tracks.contains { $0.id.kind == .subtitle && $0.isExternal } }
            #expect(c.originalSource?.url == url && c.playlist.currentItem?.url == url)
            #expect(c.model.media?.title == "Original episode 2")
            try await eventually { abs(c.model.position - 8) < 2 && (c.model.duration ?? 0) > 31 }
            let favorite = FlayerCommandID(rawValue: "flayer.menu.101_0_3_0")
            #expect(c.commandState?(favorite)?.isEnabled == true)
            #expect(c.commandState?(favorite)?.isChecked == false)
            c.perform(favorite)
            #expect(c.commandState?(favorite)?.isChecked == true)
            c.addBookmark(title: "Offline chapter")
            #expect(try f.db.scalarInt("SELECT count(*) FROM bookmarks WHERE media_id=? AND path=?",[.integer(id.mediaID),.text(url.absoluteString)]) == 1)
            #expect(try f.db.scalarInt("SELECT count(*) FROM favorites WHERE media_id=?",[.integer(id.mediaID)]) == 1)
            c.seek(.absolute(12)); try await eventually { abs(c.model.position - 12) < 1.6 }
            c.flushResumePosition()
            #expect(abs((c.library.item(id:id.mediaID)?.resumePosition ?? -99)-12) < 1.6)
            // Switch engines using the normal coordinator command, not another direct lease call.
            try await c.switchEngine(.avfoundation)
            try await eventually { c.model.engine == .avfoundation && c.model.media?.sourceURL == url }
            #expect(c.avEngine.currentSource?.url == raw)
            #expect((c.library.item(id:id.mediaID)?.playCount ?? 0) >= 2)
            #expect(c.model.bookmarks.contains { $0.title == "Offline chapter" })
            #expect(try f.db.scalarInt("SELECT count(*) FROM media") == 3)
            #expect(try f.db.scalarInt("SELECT count(*) FROM history WHERE media_id != ? OR path != ?",[.integer(id.mediaID),.text(url.absoluteString)]) == 0)
            #expect(try f.db.scalarInt("SELECT count(*) FROM history WHERE media_id=?",[.integer(id.mediaID)]) == 2)
            #expect(c.playlist.items.allSatisfy { !$0.url.path.contains("FlayerOfflineEpisodes-v1") })
            #expect(f.server.requests.count == 2)
            c.stop(); try await removable(f.store,id)
            #expect(c.model.media == nil && f.server.requests.count == 2)
            let reopened = MediaLibrary(databaseURL:f.folder.appendingPathComponent("library.sqlite"), drives:NoDrives())
            defer { reopened.close() }
            let original = try #require(reopened.item(id: id.mediaID))
            #expect(original.url == url && abs(original.resumePosition - 12) < 1.6)
            #expect(reopened.isFavorite(url: url))
            #expect(reopened.bookmarks(for: url).contains { $0.title == "Offline chapter" })
            #expect(reopened.item(for: raw) == nil)
            #expect(try reopened.database?.scalarInt("SELECT count(*) FROM media") == 3)
        }
    }
    @Test func earlyEngineFailureReleasesOnlyItsLeaseAndDoesNotWriteHistory() async throws {
        try await withFixture { f in
            let c=f.controller, id=f.identities[1]
            c.scriptedEngineOpen = { _,argument in
                #expect(argument.url.isFileURL && OfflinePlaybackSelection.isManagedBackingPath(argument.url))
                throw OfflineEpisodeError.corruptAsset
            }
            var failed = false
            do { try await f.session.openOfflineEpisode(id,using:f.store,autoplay:false,enginePreference:.avfoundation) } catch { failed = true }
            #expect(failed)
            #expect(try f.db.scalarInt("SELECT count(*) FROM history") == 0)
            try await f.store.remove(id); #expect(f.server.requests.count == 2)
        }
    }
    @Test func supersedingOpenNeverReleasesTheNewLease() async throws {
        try await withFixture { f in
            let c=f.controller, a=f.identities[1], b=f.identities[2], gate=Gate()
            c.scriptedEngineOpen = { _,_ in await gate.hold() }
            let first=Task { try await f.session.openOfflineEpisode(a,using:f.store,autoplay:false,enginePreference:.mpv) }
            defer { gate.resume(); first.cancel() }
            try await eventually { gate.reached }
            await #expect(throws: OfflineEpisodeError.pinnedOrPlaying) { try await f.store.remove(a) }
            c.scriptedEngineOpen = { _,_ in }
            try await f.session.openOfflineEpisode(b,using:f.store,autoplay:false,enginePreference:.mpv)
            gate.resume()
            switch await first.result { case .success: Issue.record("stale open was accepted"); case .failure: break }
            try await f.store.remove(a)
            await #expect(throws: OfflineEpisodeError.pinnedOrPlaying) { try await f.store.remove(b) }
            #expect(c.originalSource?.url == f.urls[2]); c.close()
            try await removable(f.store,b); #expect(f.server.requests.count == 2)
        }
    }
    @Test func cancelWhileEngineIsLoadingReturnsTheLease() async throws {
        try await withFixture { f in
            let c=f.controller, id=f.identities[1], gate=Gate()
            c.scriptedEngineOpen = { _,_ in await gate.hold() }
            let task=Task { try await f.session.openOfflineEpisode(id,using:f.store,autoplay:false,enginePreference:.mpv) }
            defer { gate.resume(); task.cancel() }
            try await eventually { gate.reached }
            c.cancelOpen(); gate.resume()
            switch await task.result { case .success: Issue.record("cancelled open succeeded"); case .failure: break }
            try await removable(f.store,id)
            #expect(try f.db.scalarInt("SELECT count(*) FROM history") == 0)
            #expect(c.model.media == nil)
        }
    }
    @Test func unrelatedProfileAndReusedLibraryIDCannotPlayAnotherEpisodesBytes() async throws {
        try await withFixture { f in
            let id=f.identities[1], c=f.controller
            var loaded = false; c.scriptedEngineOpen = { _,_ in loaded = true }
            let foreignRoot=f.folder.appendingPathComponent("other")
            try FileManager.default.createDirectory(at:foreignRoot,withIntermediateDirectories:false)
            let foreign=try OfflineEpisodeService(cacheParent:foreignRoot)
            do { try await f.session.openOfflineEpisode(id,using:foreign); Issue.record("foreign store accepted") } catch {}
            try f.db.run("UPDATE media SET path=? WHERE id=?", [.text(f.urls[2].absoluteString+".new"),.integer(id.mediaID)])
            await #expect(throws: OfflineEpisodeError.identityChanged) {
                try await f.session.openOfflineEpisode(id,using:f.store)
            }
            #expect(!loaded)
            #expect(try f.db.scalarInt("SELECT count(*) FROM history") == 0)
            #expect(try f.db.scalarInt("SELECT count(*) FROM media") == 3)
        }
    }
}
