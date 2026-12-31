import Foundation
import os
import Security
import Testing
@testable import Flayer

final class Osub073RecordingBackend: TranslationCredentialBackend, Sendable {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    private let values = OSAllocatedUnfairLock(initialState: [String: Data]())
    func readData(service: String, account: String) -> (OSStatus, Data?) {
        calls.withLock { $0 += 1 }
        return values.withLock { records -> (OSStatus, Data?) in
            guard let data = records[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }
    func readAttributes(service: String, account: String) -> OSStatus {
        calls.withLock { $0 += 1 }; return values.withLock { $0[account] == nil ? errSecItemNotFound : errSecSuccess }
    }
    func write(_ data: Data, service: String, account: String) -> OSStatus {
        calls.withLock { $0 += 1 }; values.withLock { $0[account] = data }; return errSecSuccess
    }
    func delete(service: String, account: String) -> OSStatus {
        calls.withLock { $0 += 1 }; values.withLock { $0[account] = nil }; return errSecSuccess
    }
}

enum Osub073Payload {
    static func srt(_ text: String = "1") -> Data { Data("1\n00:00:00,000 --> 00:00:01,000\n\(text)\n".utf8) }
    static let html = Data("<!DOCTYPE html><html><body>Unavailable</body></html>".utf8)
    static let json = Data(#"{"error":"unavailable"}"#.utf8)
    static let headerOnlyVTT = Data("WEBVTT\n\n".utf8)
    static let vobSub = Data([0, 0, 1, 0xba, 0x44, 0, 1, 0])
}

extension DriveStubSerial {
    @Suite(.serialized) @MainActor struct OpenSubtitlesAppKey073PanelTests {
        @Test func isolationNeverReadsTheSystemStoreOrBundleButExplicitFakeCredentialsStillWork() async throws {
            let backend = Osub073RecordingBackend(), resourceReads = OSAllocatedUnfairLock(initialState: 0)
            let installed = try Osub073.json(["format": 1, "opensubtitles": Osub073.built])
            let lookup = MetadataKeyLookup(bundleResource: { resourceReads.withLock { $0 += 1 }; return installed }, isolated: false)
            let vault = TranslationCredentialStore(service: "org.flayer.tests." + UUID().uuidString, backend: backend)
            let service = try OpenSubtitlesRESTClient(credentials: vault, session: URLSession(configuration: DriveStubProtocol.configuration),
                                                      keys: lookup, isolated: true)
            let folder = try ArtworkTestSupport.scratchFolder("osub-isolation")
            defer { try? FileManager.default.removeItem(at: folder) }
            DriveStubProtocol.install(answers: [])
            await FlayerUITestEnvironment.$renderRoot.withValue(folder) {
                let guardedLookup = MetadataKeyLookup(bundleResource: { resourceReads.withLock { $0 += 1 }; return installed })
                #expect(guardedLookup.builtInOpenSubtitlesKey() == nil)
                var panelClients = 0
                let panel = OnlineSubtitleState(defaults: nil, makeClient: { panelClients += 1; return service })
                panel.refreshKey()
                #expect(!panel.hasToken && !panel.hasKey && panelClients == 0)
                #expect(!OnlineSubtitleLoginServices.live.hasToken())
                #expect(!service.keyStatus.hasKey && !service.hasLoginToken)
                await #expect(throws: OpenSubtitlesRESTError.missingAPIKey) { try await service.search(mediaURL: Osub073.media) }
                #expect(throws: OpenSubtitlesRESTError.credentialUnavailable) { try service.saveLoginToken(Osub073.token) }
                await #expect(throws: OpenSubtitlesRESTError.credentialUnavailable) { try await service.logout() }
            }
            var snapshotFactories = 0
            let snapshotOnly = OnlineSubtitleState(defaults: nil, isolated: true, makeClient: { snapshotFactories += 1; return service })
            snapshotOnly.refreshKey()
            #expect(!snapshotOnly.hasKey && !snapshotOnly.hasToken && snapshotFactories == 0)
            #expect(backend.calls.withLock { $0 } == 0 && resourceReads.withLock { $0 } == 0 && DriveStubProtocol.requests.isEmpty)
            let fake = Osub073Vault(key: Osub073.saved)
            let injected = try OpenSubtitlesRESTClient(credentials: fake, session: .init(configuration: DriveStubProtocol.configuration),
                                                       keys: lookup, isolated: true)
            DriveStubProtocol.install(answers: [.init(body: Osub073.empty)])
            _ = try await injected.search(mediaURL: Osub073.media)
            #expect(fake.record.withLock { $0.reads == [Osub073.keySlot, Osub073.tokenSlot] })
            let onlyFake = DriveStubProtocol.requests.first?.value(forHTTPHeaderField: "Api-Key") == Osub073.saved
            #expect(onlyFake && resourceReads.withLock { $0 } == 0)
        }

        /// Only the playback engine, system credentials and HTTP are substituted.
        /// Panel entry points, real playback generations and the settings refresh are unchanged.
        private func withPanel(_ body: @MainActor (OnlineSubtitleState, FlayerSession, OpenSubtitlesRESTClient, URL) async throws -> Void) async throws {
            let folder = try ArtworkTestSupport.scratchFolder("osub-panel")
            defer { try? FileManager.default.removeItem(at: folder) }
            let vault = Osub073Vault(key: Osub073.saved, token: Osub073.token)
            let client = try Osub073.service(vault)
            let state = OnlineSubtitleState(defaults: nil, isolated: false, makeClient: { client })
            state.announce = { _ in }
            try await FlayerUITestEnvironment.$renderRoot.withValue(folder) {
                try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
                    let pref = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("settings.json"),
                                                      mediaServerTokens: MemoryMediaServerTokenStore())
                    try await FlayerPreferencesStore.$scopedStore.withValue(pref) {
                        let db = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
                        defer { db.close() }
                        let playlist = PlaylistStore(fileURL: folder.appendingPathComponent("queue.json"), preferences: nil, persistHistory: false)
                        var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                                      persistHistory: false, playbackRangeStorageURL: nil)
                        config.autoReuseTranscripts = false; config.similarFiles = .selected
                        let player = PlaybackCoordinator(configuration: config, playlist: playlist, library: db)
                        player.scriptedEngineOpen = { _, _ in }
                        let session = FlayerSession(controller: player)
                        session.attachedPreferences = pref
                        do { try await body(state, session, client, folder) }
                        catch { await player.shutdown(); throw error }
                        await player.shutdown()
                    }
                }
            }
        }

        private func open(_ name: String, in folder: URL, on session: FlayerSession) async throws {
            let file = folder.appendingPathComponent(name).appendingPathExtension("wav")
            try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: [UInt8](repeating: 0, count: 3200))).write(to: file)
            try await session.controller.open(.init(source: .url(file), autoplay: false, enginePreference: .mpv))
        }

        @Test func panelAppearanceScriptAndPlayingAnotherItemAreSilentUntilExplicitSearch() async throws {
            try await withPanel { state, session, _, folder in
                DriveStubProtocol.install(answers: [.init(body: Osub073.rows)])
                state.refreshKey() // onAppear and window-activation action
                #expect(state.keyStatus == .init(source: .builtIn, hasSavedKey: true) && state.hasToken)
                state.script = .traditional; state.script = .all
                try await open("时轨之门", in: folder, on: session) // l10n-ignore
                #expect(state.currentTitle(session) == "时轨之门.wav") // l10n-ignore
                try await open("晴空物语", in: folder, on: session) // l10n-ignore
                #expect(state.currentTitle(session) == "晴空物语.wav") // l10n-ignore
                #expect(DriveStubProtocol.requests.isEmpty && !state.searching && state.downloading == nil)
                let work = try #require(state.search(session)); await work.value
                #expect(state.hits.map(\.id) == ["42"] && DriveStubProtocol.requests.count == 1)
                #expect(DriveStubProtocol.requests.first?.httpMethod == "GET")
            }
        }

        @Test func shippedDownloadDisplaysRemainingThenLoadsExactlyTheSameFileWithoutARequest() async throws {
            try await withPanel { state, session, _, folder in
                state.script = .all
                try await open("雾港的回声", in: folder, on: session) // l10n-ignore
                let link = try Osub073.json(["link": Osub073.link, "remaining": 2])
                let payload = Data("1\n00:00:00,000 --> 00:00:01,000\n1\n".utf8)
                DriveStubProtocol.install(answers: [.init(body: Osub073.rows), .init(body: link), .init(body: payload)])
                let search = try #require(state.search(session)); await search.value
                let hit = try #require(state.hits.first), download = try #require(state.download(hit, session: session))
                await download.value
                #expect(state.message == FL("已加载 \(hit.fileName)，剩余下载次数：\(2)"))
                let installed = FlayerSubtitleCaches.application.online.appendingPathComponent("雾港的回声.42.en.srt") // l10n-ignore
                #expect(try Data(contentsOf: installed) == payload)
                let again = try #require(state.download(hit, session: session)); await again.value
                #expect(state.message == FL("已加载 \(hit.fileName)"))
                #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["GET", "POST", "GET"])
            }
        }

        private func shippedResult(_ state: OnlineSubtitleState, session: FlayerSession,
                                   format: String = "srt") async throws -> (OnlineSubtitleHit, URL) {
            state.script = .all
            let fileName = "时轨之门.\(format)" // l10n-ignore
            let rows = try Osub073.json(["data": [["attributes": ["language": "en", "files": [["file_id": 42, "file_name": fileName]]]]]])
            DriveStubProtocol.install(answers: [.init(body: rows)])
            let search = try #require(state.search(session)); await search.value
            let hit = try #require(state.hits.first)
            let mediaURL = try #require(session.controller.originalSource?.url)
            let target = OnlineSubtitleState.Target(url: mediaURL, generation: session.controller.generation, cacheGeneration: nil)
            let file = FlayerSubtitleCaches.application.online.appendingPathComponent(OnlineSubtitleState.cacheFileName(target, hit: hit))
            return (hit, file)
        }

        private func serveDownload(_ bytes: Data) throws {
            let reply = try Osub073.json(["link": Osub073.link])
            DriveStubProtocol.install(answers: [.init(body: reply), .init(body: bytes)])
        }

        @Test func htmlSuccessResponseIsNeverWrittenOrAttached() async throws {
            try await withPanel { state, session, _, folder in
                try await open("时轨之门", in: folder, on: session) // l10n-ignore
                let (hit, file) = try await shippedResult(state, session: session)
                try serveDownload(Osub073Payload.html)
                var attachments = 0
                let task = try #require(state.download(hit, session: session, attaching: { _, generation in
                    attachments += 1
                    return generation
                }))
                await task.value
                #expect(attachments == 0 && !FileManager.default.fileExists(atPath: file.path))
                #expect(state.message == FL("下载失败：\(OpenSubtitlesRESTError.invalidResponse.localizedDescription)"))
                #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["POST", "GET"])
            }
        }

        @Test func invalidCachedBytesReplaceOnlyThatFileInTheSameClick() async throws {
            try await withPanel { state, session, _, folder in
                try await open("晴空物语", in: folder, on: session) // l10n-ignore
                let (hit, file) = try await shippedResult(state, session: session)
                let sibling = file.deletingLastPathComponent().appendingPathComponent("neighbor.srt")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Osub073Payload.html.write(to: file)
                try Data([2]).write(to: sibling)
                let fresh = Osub073Payload.srt()
                try serveDownload(fresh)
                var attached: [URL] = []
                let task = try #require(state.download(hit, session: session, attaching: { url, generation in
                    attached.append(url)
                    return generation
                }))
                await task.value
                #expect(attached == [file] && (try? Data(contentsOf: file)) == fresh)
                #expect(state.message == FL("已加载 \(hit.fileName)"))
                #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["POST", "GET"])
                #expect(try Data(contentsOf: sibling) == Data([2]))
            }
        }

        @Test func genericMPVFailureNeverEvictsValidatedCache() async throws {
            try await withPanel { state, session, _, folder in
                try await open("星环战记", in: folder, on: session) // l10n-ignore
                let (hit, file) = try await shippedResult(state, session: session)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let payload = Osub073Payload.srt()
                try payload.write(to: file)
                DriveStubProtocol.install(answers: [])
                let failure = MPVBackendError.operation("fixture")
                var attached: [URL] = []
                for _ in 0..<2 {
                    let task = try #require(state.download(hit, session: session, attaching: { url, _ in
                        attached.append(url)
                        throw failure
                    }))
                    await task.value
                    #expect(try Data(contentsOf: file) == payload)
                    #expect(state.message == FL("下载失败：\(failure.localizedDescription)"))
                }
                #expect(attached == [file, file] && DriveStubProtocol.requests.isEmpty)
            }
        }

        @Test func headerOnlyVTTAndVobSubAreNotRefusedByThePanel() async throws {
            try await withPanel { state, session, _, folder in
                try await open("雾港的回声", in: folder, on: session) // l10n-ignore
                for (format, bytes) in [("vtt", Osub073Payload.headerOnlyVTT), ("sub", Osub073Payload.vobSub)] {
                    let (hit, file) = try await shippedResult(state, session: session, format: format)
                    try serveDownload(bytes)
                    var attached: [URL] = []
                    let task = try #require(state.download(hit, session: session, attaching: { url, generation in
                        attached.append(url)
                        return generation
                    }))
                    await task.value
                    #expect(attached == [file] && (try? Data(contentsOf: file)) == bytes)
                    #expect(state.message == FL("已加载 \(hit.fileName)"))
                    #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["POST", "GET"])
                }
            }
        }

        @Test func panelKeepsResultsOrEmptyTextOnExpiryAndReportsAnonymousFailureAndDownloadExpiry() async throws {
            try await withPanel { state, session, client, folder in
                state.script = .all
                try await open("星环战记", in: folder, on: session) // l10n-ignore
                for outcome in ["results", "empty", "error"] {
                    try client.saveLoginToken(Osub073.token); state.refreshKey()
                    try #require(state.hasToken)
                    let answer: DriveStubProtocol.Answer = outcome == "error" ? .init(status: 429) :
                        .init(body: outcome == "results" ? Osub073.rows : Osub073.empty)
                    DriveStubProtocol.install(answers: [.init(status: 401), answer])
                    let job = try #require(state.search(session)); await job.value
                    #expect(!state.hasToken && DriveStubProtocol.requests.count == 2)
                    let expired = OpenSubtitlesRESTError.signInExpired.localizedDescription
                    switch outcome {
                    case "results": #expect(state.hits.map(\.id) == ["42"] && state.message == expired)
                    case "empty": #expect(state.hits.isEmpty && state.message == expired + " " + OnlineSubtitleRules.emptyMessage(.all))
                    default: #expect(state.hits.isEmpty && state.message == FL("搜索失败：\(OpenSubtitlesRESTError.rateLimited.localizedDescription)"))
                    }
                }
                try client.saveLoginToken(Osub073.token); state.refreshKey()
                DriveStubProtocol.install(answers: [.init(body: Osub073.rows), .init(status: 401)])
                let job = try #require(state.search(session)); await job.value
                let item = try #require(state.hits.first), download = try #require(state.download(item, session: session))
                await download.value
                #expect(!state.hasToken && state.message == FL("下载失败：\(OpenSubtitlesRESTError.signInExpired.localizedDescription)"))
                #expect(DriveStubProtocol.requests.map(\.httpMethod) == ["GET", "POST"])
            }
        }
    }
}

@Suite @MainActor struct OpenSubtitlesAppKey073CacheTests {
    typealias Target = OnlineSubtitleState.Target
    @Test func preservedSuffixAvoidsCollisionsAndOldNamesAreIgnoredUntilCacheClear() async throws {
        let root = try ArtworkTestSupport.scratchFolder("osub-cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FlayerSubtitleCaches.besideDatabase(root.appendingPathComponent("db"))
        let media = root.appendingPathComponent(String(repeating: "雾港的回声", count: 26) + ".mkv") // l10n-ignore
        let target = Target(url: media, generation: 1, cacheGeneration: cache.downloadGeneration)
        let state = OnlineSubtitleState(defaults: nil), hits = [Osub073.hit(42), Osub073.hit(43)]
        state.announce = { _ in }
        await state.search(for: target, current: { target }, using: { _, _ in hits }).value
        let names = hits.map { OnlineSubtitleState.cacheFileName(target, hit: $0) }
        #expect(names[0].hasSuffix(".42.en.srt") && names[1].hasSuffix(".43.en.srt") && names.allSatisfy { $0.utf8.count <= 200 })
        let ext = String(repeating: "x", count: 26)
        let longExtension = OnlineSubtitleHit(id: "42", language: "en", fileName: hits[0].fileName, release: "", rating: 0,
                                              downloads: 0, format: ext, downloadID: "42")
        let longName = OnlineSubtitleState.cacheFileName(target, hit: longExtension)
        #expect(longName.utf8.count <= 200 && longName.hasSuffix(".42.en." + ext))
        try FileManager.default.createDirectory(at: cache.online, withIntermediateDirectories: true)
        let oldName = WebDAVClient.safeFileName(media.deletingPathExtension().lastPathComponent + ".en.srt")
        let old = cache.online.appendingPathComponent(oldName)
        try Data([8]).write(to: old)
        var fetches = 0, attached: [URL] = []
        for index in [0, 1, 0] {
            let hit = hits[index], file = cache.online.appendingPathComponent(names[index])
            let work = try #require(state.download(hit, current: { target }, fetchDetails: { _, _ in
                fetches += 1
                return .init(data: Osub073Payload.srt(String(index)), remaining: 3, resetTime: nil)
            }, persist: { data, _ in try data.write(to: file, options: .atomic); return file },
               lookup: { _ in file }, attach: { url, generation in attached.append(url); return generation }, didAttach: {}))
            await work.value
            if attached.count < 3 { #expect(state.message == FL("已加载 \(hit.fileName)，剩余下载次数：\(3)")) }
            else { #expect(state.message == FL("已加载 \(hit.fileName)")) }
        }
        #expect(fetches == 2 && attached.map(\.lastPathComponent) == [names[0], names[1], names[0]])
        #expect(try Data(contentsOf: old) == Data([8]))
        let outside = root.appendingPathComponent("retained.srt"); try Data([9]).write(to: outside)
        try cache.clear(translationDirectory: nil)
        #expect(cache.downloadGeneration != target.cacheGeneration && !FileManager.default.fileExists(atPath: cache.online.path))
        #expect(try Data(contentsOf: outside) == Data([9]))
    }

    @Test func lookupRejectsEmptyLinkDirectoryAndOversizeButAcceptsTheExactLimit() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("osub-invalid")
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = Target(url: Osub073.media, generation: 4, cacheGeneration: nil), hit = Osub073.hit()
        let state = OnlineSubtitleState(defaults: nil)
        state.announce = { _ in }
        await state.search(for: target, current: { target }, using: { _, _ in [hit] }).value
        let outside = dir.appendingPathComponent("retained.srt"), fresh = dir.appendingPathComponent("fresh.srt")
        try Data([9]).write(to: outside)
        for kind in ["empty", "link", "directory", "oversize", "exact"] {
            let candidate = dir.appendingPathComponent(kind)
            switch kind {
            case "link": try FileManager.default.createSymbolicLink(at: candidate, withDestinationURL: outside)
            case "directory": try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
            default:
                try (kind == "exact" ? Osub073Payload.vobSub : Data()).write(to: candidate)
                if kind != "empty" {
                    let handle = try FileHandle(forWritingTo: candidate)
                    try handle.truncate(atOffset: UInt64(SubtitleTranslationService.maximumInputBytes + (kind == "exact" ? 0 : 1)))
                    try handle.close()
                }
            }
            var fetched = false, attached: URL?
            let task = try #require(state.download(hit, current: { target }, fetch: { _ in fetched = true; return Osub073Payload.srt() },
                persist: { data, _ in try data.write(to: fresh); return fresh }, lookup: { _ in candidate },
                attach: { url, generation in attached = url; return generation }, didAttach: {}))
            await task.value
            #expect(fetched == (kind != "exact") && attached == (kind == "exact" ? candidate : fresh))
        }
        #expect(try Data(contentsOf: outside) == Data([9]))
    }

    @Test func obsoleteContentCheckLeavesTheFileAndNewOwnerAlone() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("osub-content-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = Target(url: Osub073.media, generation: 3, cacheGeneration: nil), hit = Osub073.hit()
        let state = OnlineSubtitleState(defaults: nil)
        let file = dir.appendingPathComponent(OnlineSubtitleState.cacheFileName(target, hit: hit))
        state.announce = { _ in }
        for change in ["media", "cache", "cancel", "replacement"] {
            var current = target, fetched = 0, saved = 0, attached = 0, notices = 0
            await state.search(for: target, current: { current }, using: { _, _ in [hit] }).value
            try Osub073Payload.html.write(to: file, options: .atomic)
            let replacement = Osub073Payload.srt()
            let job = try #require(state.download(hit, current: { current }, fetchDetails: { _, _ in
                fetched += 1
                return .init(data: replacement)
            }, persist: { _, _ in saved += 1; return file }, lookup: { _ in file },
                inspectCache: { cached in
                    let inspected = await cached.contentIsUsable()
                    #expect(!inspected)
                    // The worker has inspected the old file; resume into a new owner or inode.
                    switch change {
                    case "media": current = .init(url: target.url, generation: 4, cacheGeneration: nil)
                    case "cache": current = .init(url: target.url, generation: 3, cacheGeneration: UUID())
                    case "cancel": state.cancelDownload(silently: true)
                    default:
                        do { try replacement.write(to: file, options: .atomic) }
                        catch { Issue.record("Could not replace the fixture cache file") }
                    }
                    return inspected
                }, attach: { _, generation in attached += 1; return generation }, didAttach: { notices += 1 }))
            await job.value
            #expect(fetched == 0 && saved == 0 && attached == 0 && notices == 0 && state.message == nil)
            #expect(try Data(contentsOf: file) == (change == "replacement" ? replacement : Osub073Payload.html))
        }
    }


    @Test func staleCancelledOrReplacedCachedAttachmentNeverUnlinksANewerFile() async throws {
        let dir = try ArtworkTestSupport.scratchFolder("osub-fences")
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = Target(url: Osub073.media, generation: 3, cacheGeneration: nil), hit = Osub073.hit()
        let state = OnlineSubtitleState(defaults: nil), file = dir.appendingPathComponent(OnlineSubtitleState.cacheFileName(target, hit: hit))
        state.announce = { _ in }
        for kind in ["target", "cache", "cancel", "urlCancel", "replacement"] {
            var current = target
            await state.search(for: target, current: { current }, using: { _, _ in [hit] }).value
            let original = Osub073Payload.srt("1"), replacement = Osub073Payload.srt("2")
            try original.write(to: file, options: .atomic)
            var noticed = false
            let job = try #require(state.download(hit, current: { current }, fetch: { _ in Issue.record("cache miss"); return Data() },
                persist: { _, _ in Issue.record("unexpected write"); return file }, lookup: { _ in file }, attach: { _, _ in
                    switch kind {
                    case "target": current = .init(url: target.url, generation: 4, cacheGeneration: nil)
                    case "cache": current = .init(url: target.url, generation: 3, cacheGeneration: UUID())
                    case "cancel": state.cancelDownload(silently: true)
                    case "urlCancel": throw URLError(.cancelled)
                    default: try replacement.write(to: file, options: .atomic)
                    }
                    throw OpenSubtitlesRESTError.invalidResponse
                }, didAttach: { noticed = true }))
            await job.value
            let contents = try Data(contentsOf: file)
            #expect(!noticed && contents == (kind == "replacement" ? replacement : original))
            if kind != "replacement" { #expect(state.message == nil) }
        }
    }
}
