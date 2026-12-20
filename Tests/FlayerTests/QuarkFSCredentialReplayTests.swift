import Darwin
import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("QuarkFS credential replay protection", .serialized)
struct QuarkFSCredentialReplayTests {
    private static let silentWAV: Data = {
        let samples = 8_000 * 4
        var result = Data()
        func put<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
        }
        result.append(contentsOf: "RIFF".utf8); put(UInt32(36 + samples * 2))
        result.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(8_000)); put(UInt32(16_000)); put(UInt16(2)); put(UInt16(16))
        result.append(contentsOf: "data".utf8); put(UInt32(samples * 2))
        result.append(Data(count: samples * 2))
        return result
    }()

    private static func basic(_ user: String, _ password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-t17-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func withPlayer(_ body: (PlaybackCoordinator) async throws -> Void) async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defaults = TemporaryDefaults.make()
        let configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                             persistHistory: false, playbackRangeStorageURL: nil)
        let library = MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite"))
        let player = PlaybackCoordinator(configuration: configuration,
                                         playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults),
                                         library: library, commandDefaults: defaults, installsCommandRuntime: false)
        player.transcriptCache = FlayerTranscriptCache(
            directory: dir.appendingPathComponent("Transcripts", isDirectory: true),
            translationDirectory: dir.appendingPathComponent("TranslatedSubtitles", isDirectory: true),
            writesLegacyCache: { false }
        )
        defer { library.close() }
        do { try await body(player) }
        catch { await player.shutdown(); throw error }
        await player.shutdown()
    }

    private func makeQuarkWorld(port: Int, version: String = "1.1.3", withCredentials: Bool = true) throws -> ReplayQuarkWorld {
        try #require(port != QuarkFSBridge.defaultPort)
        let world = try ReplayQuarkWorld()
        if withCredentials {
            try world.writeCredentials()
            try world.writeRecord()
        }
        let settings = try JSONSerialization.data(withJSONObject: ["infusePort": port])
        world.set(version: version, running: true, listeners: [world.engineListener], settingsData: settings)
        return world
    }

    private func makeRegistry(world: ReplayQuarkWorld,
                              listeners: (@Sendable (Int) -> [QuarkFSBridge.LoopbackListener])? = nil) -> (RemoteDriveRegistry, QuarkFSBridge) {
        let bridge = world.makeBridge(listeners: listeners)
        let starter = QuarkFSStarter(bridge: bridge, launch: { world.launched() }, timeout: 0.2, interval: 0.01)
        let registry = RemoteDriveRegistry()
        registry.setProviders([bridge.provider(starter: starter)], for: .quarkFS)
        return (registry, bridge)
    }

    // MARK: 1. DriveResolutionCache policy (QuarkFS skipped; plain WebDAV & PikPak-style preserved)

    @Test func driveResolutionCacheSkipsRequestCheckedProvidersAndKeepsOtherDrives() throws {
        let baseInstant = Date(timeIntervalSince1970: 1_900_000_000)
        var now = baseInstant
        let cache = DriveResolutionCache(now: { now })

        // QuarkFS 1.1.3+ (requestCredentials != nil) must never enter or replay from DriveResolutionCache.
        let modernWorld = try makeQuarkWorld(port: 19_101, version: "1.1.3", withCredentials: true)
        let (modernRegistry, _) = makeRegistry(world: modernWorld)
        let modernStable = MediaSource(url: URL(string: "http://127.0.0.1:19101/Movies/Clip.mkv")!, kind: .url)
        var modernResolved = modernStable
        modernResolved.headers["Authorization"] = Self.basic("quarkuser", modernWorld.password)
        #expect(modernRegistry.requiresRequestAuthorization(for: modernStable.url))
        cache.store(modernResolved, source: modernStable, resolver: modernRegistry, expectedRevision: modernRegistry.resolutionCacheRevision)
        #expect(cache.lookup(source: modernStable, resolver: modernRegistry) == nil)

        // Legacy QuarkFS 1.1.2 (also has requestCredentials != nil) is likewise not replayed from cache.
        let legacyWorld = try makeQuarkWorld(port: 19_102, version: "1.1.2", withCredentials: false)
        let (legacyRegistry, _) = makeRegistry(world: legacyWorld)
        let legacyStable = MediaSource(url: URL(string: "http://127.0.0.1:19102/Movies/Legacy.mkv")!, kind: .url)
        #expect(legacyRegistry.requiresRequestAuthorization(for: legacyStable.url))
        cache.store(legacyStable, source: legacyStable, resolver: legacyRegistry, expectedRevision: legacyRegistry.resolutionCacheRevision)
        #expect(cache.lookup(source: legacyStable, resolver: legacyRegistry) == nil)

        // Plain WebDAV with Basic auth (requestCredentials == nil) still caches for up to 30 s.
        let plainRegistry = RemoteDriveRegistry()
        let plainBase = URL(string: "https://dav.example.invalid/media/")!
        let plainProvider = WebDAVDriveProvider(id: "webdav:plain", displayName: "Plain WebDAV", baseURL: plainBase,
                                                credentials: { .init(username: "alice", password: "fixture-password-012345") })
        plainRegistry.setProviders([plainProvider], for: .webDAV)
        let plainStable = MediaSource(url: plainBase.appendingPathComponent("Episode.mkv"), kind: .url)
        var plainResolved = plainStable
        plainResolved.headers["Authorization"] = Self.basic("alice", "fixture-password-012345")
        #expect(!plainRegistry.requiresRequestAuthorization(for: plainStable.url))
        cache.store(plainResolved, source: plainStable, resolver: plainRegistry, expectedRevision: plainRegistry.resolutionCacheRevision)
        now = baseInstant.addingTimeInterval(29)
        let plainHit = try #require(cache.lookup(source: plainStable, resolver: plainRegistry))
        #expect(plainHit.headers["Authorization"] == Self.basic("alice", "fixture-password-012345"))
        now = baseInstant.addingTimeInterval(30)
        #expect(cache.lookup(source: plainStable, resolver: plainRegistry) == nil)

        // PikPak-style drive redirecting to a signed CDN URL still caches.
        now = baseInstant
        let pikPakBase = URL(string: "https://dav.pikpak.example.invalid/")!
        let pikPakProvider = WebDAVDriveProvider(id: "webdav:pikpak", displayName: "PikPak", baseURL: pikPakBase,
                                                 credentials: { .init(username: "pikuser", password: "fixture-password-678901") })
        plainRegistry.setProviders([pikPakProvider], for: .webDAV)
        let pikPakStable = MediaSource(url: pikPakBase.appendingPathComponent("Film.mp4"), kind: .url)
        let leaseExpiry = Int(baseInstant.timeIntervalSince1970) + 120
        var pikPakResolved = pikPakStable
        pikPakResolved.url = URL(string: "https://cdn.example.invalid/signed/Film.mp4?expires=\(leaseExpiry)")!
        #expect(!plainRegistry.requiresRequestAuthorization(for: pikPakStable.url))
        cache.store(pikPakResolved, source: pikPakStable, resolver: plainRegistry, expectedRevision: plainRegistry.resolutionCacheRevision)
        now = baseInstant.addingTimeInterval(20)
        #expect(cache.lookup(source: pikPakStable, resolver: plainRegistry)?.url == pikPakResolved.url)
    }

    @Test(.timeLimit(.minutes(1)))
    func reopeningQuarkFSWithinCacheWindowAfterListenerTakeoverNeverSendsHeaderToStranger() async throws {
        let wav = Self.silentWAV
        let sidecarListed = AsyncStream<Void>.makeStream()
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND", request.header("depth") == "1" {
                sidecarListed.continuation.yield(())
                return .notFound
            }
            return request.path == "/Movies/Clip.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let expectedAuth = Self.basic("quarkuser", world.password)
        let (registry, _) = makeRegistry(world: world)

        try await withPlayer { player in
            let fileURL = origin.appendingPathComponent("Movies/Clip.wav")
            var clock = Date(timeIntervalSince1970: 1_900_000_000)
            player.drives = registry
            player.driveResolutionCache = DriveResolutionCache(now: { clock })
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            // First open succeeds while the recorded engine owns the loopback listener.
            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(player.item.stage == .ready)
            #expect(!server.requests.isEmpty)
            #expect(server.requests.allSatisfy { $0.header("authorization") == expectedAuth })
            #expect(player.driveResolutionCache.lookup(source: MediaSource(url: fileURL, kind: .url), resolver: registry) == nil)

            // Engine stops and a stranger binds 127.0.0.1:<port> within the 30-second cache window.
            server.clearRequests()
            clock.addTimeInterval(5)
            world.set(listeners: [.init(pid: 9101, path: "/usr/local/bin/other-server", loopbackOnly: true)])

            do {
                try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Reopen after listener takeover must fail closed")
            } catch let error as FlayerError {
                #expect(error.detail == "quarkfs.portTaken")
            }
            #expect(server.requests.isEmpty, "stranger must receive zero requests after takeover")
            #expect(server.requests.allSatisfy { $0.header("authorization") == nil })

            // Even if the engine simply dies without a stranger, reopen must not replay cached auth.
            world.set(alive: false, listeners: [world.engineListener])
            clock.addTimeInterval(2)
            do {
                try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                Issue.record("Reopen after engine stop must fail closed")
            } catch let error as FlayerError {
                #expect(error.detail == "quarkfs.notRunning")
            }
            #expect(server.requests.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func plainWebDAVAndPikPakStyleDrivesStillReplayFromCacheWithoutSecondResolve() async throws {
        let wav = Self.silentWAV
        let cdnServer = try LoopbackHTTPServer { _ in .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav) }
        let cdnOrigin = try await cdnServer.start()
        defer { cdnServer.stop() }

        let sidecarListed = AsyncStream<Void>.makeStream()
        let davServer = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND", request.header("depth") == "1" {
                sidecarListed.continuation.yield(())
                return .notFound
            }
            switch request.path {
            case "/plain/Episode.wav":
                return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
            case "/pikpak/Episode.wav":
                let target = cdnOrigin.appendingPathComponent("signed/Episode.wav").absoluteString + "?expires=1900000120"
                return .redirect(target, status: 302)
            default:
                return .notFound
            }
        }
        let davOrigin = try await davServer.start()
        defer { davServer.stop() }

        let plainProvider = WebDAVDriveProvider(
            id: "webdav:plain", displayName: "Plain WebDAV",
            baseURL: davOrigin.appendingPathComponent("plain/"),
            credentials: { .init(username: "alice", password: "fixture-password-plain") }
        )
        let pikPakProvider = WebDAVDriveProvider(
            id: "webdav:pikpak", displayName: "PikPak",
            baseURL: davOrigin.appendingPathComponent("pikpak/"),
            credentials: { .init(username: "pikuser", password: "fixture-password-pikpak") }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([plainProvider, pikPakProvider], for: .webDAV)

        try await withPlayer { player in
            var clock = Date(timeIntervalSince1970: 1_900_000_000)
            player.drives = registry
            player.driveResolutionCache = DriveResolutionCache(now: { clock })

            var opened: [MediaSource] = []
            player.scriptedEngineOpen = { _, resolved in opened.append(resolved) }
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            // Plain WebDAV with Basic auth: second open within 30 s replays from cache (no second resolve probe).
            let plainFile = davOrigin.appendingPathComponent("plain/Episode.wav")
            try await player.open(.init(source: .url(plainFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(davServer.requests.filter { !($0.method == "PROPFIND" && $0.header("depth") == "1") }.count == 1)
            #expect(davServer.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "1" }.count == 1)
            clock.addTimeInterval(10)
            try await player.open(.init(source: .url(plainFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(davServer.requests.filter { !($0.method == "PROPFIND" && $0.header("depth") == "1") }.count == 1,
                    "plain WebDAV must not issue a second resolve round trip")
            #expect(davServer.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "1" }.count == 2)
            #expect(opened.count == 2)
            #expect(opened.allSatisfy { $0.headers["Authorization"] == Self.basic("alice", "fixture-password-plain") })

            // PikPak-style redirect drive: second open within 30 s replays signed CDN URL (no second resolve probe).
            davServer.clearRequests()
            opened.removeAll()
            let pikPakFile = davOrigin.appendingPathComponent("pikpak/Episode.wav")
            try await player.open(.init(source: .url(pikPakFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(davServer.requests.filter { !($0.method == "PROPFIND" && $0.header("depth") == "1") }.count == 1)
            #expect(davServer.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "1" }.count == 1)
            clock.addTimeInterval(10)
            try await player.open(.init(source: .url(pikPakFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(davServer.requests.filter { !($0.method == "PROPFIND" && $0.header("depth") == "1") }.count == 1,
                    "PikPak-style drive must not issue a second resolve round trip")
            #expect(davServer.requests.filter { $0.method == "PROPFIND" && $0.header("depth") == "1" }.count == 2)
            #expect(opened.count == 2)
            #expect(opened.allSatisfy { $0.url.host == cdnOrigin.host && $0.url.port == cdnOrigin.port && $0.headers.isEmpty })
        }
    }

    // MARK: 2. Open path re-check immediately before handing to mpv / AVFoundation (including port change & provider removal), and healthy seek ordering

    @Test(.timeLimit(.minutes(1)))
    func openPathRechecksOwnershipImmediatelyBeforeHandingToEngines() async throws {
        let wav = Self.silentWAV
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/LiveCheck.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let (registry, _) = makeRegistry(world: world)
        let fileURL = origin.appendingPathComponent("Movies/LiveCheck.wav")

        for engine in [FlayerEngineKind.mpv, .avfoundation] {
            world.set(listeners: [world.engineListener])
            server.clearRequests()

            try await withPlayer { player in
                player.drives = registry
                player.systemProxyApplies = { _ in false }
                var handedOffToHook = false
                player.willLoadNetworkMedia = { kind, resolved in
                    #expect(kind == engine)
                    #expect(resolved.headers["Authorization"] == Self.basic("quarkuser", world.password))
                    handedOffToHook = true
                    // Clear the legitimate resolveForOpen probe; now simulate takeover BEFORE core.load / avEngine.load.
                    server.clearRequests()
                    world.set(listeners: [.init(pid: 9202, path: "/usr/local/bin/other-server", loopbackOnly: true)])
                }

                do {
                    try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
                    Issue.record("Open on \(engine) must refuse handoff after listener takeover")
                } catch let error as FlayerError {
                    #expect(error.detail == "quarkfs.portTaken", "engine=\(engine)")
                }
                #expect(handedOffToHook)
                #expect(server.requests.isEmpty, "engine \(engine) must send zero requests to the stranger")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func portChangeAndProviderRemovalBetweenResolveAndHandOffFailClosedOnBothEngines() async throws {
        let wav = Self.silentWAV
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/PortChange.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let otherPort = port == 19_798 ? 19_797 : 19_798
        let fileURL = origin.appendingPathComponent("Movies/PortChange.wav")

        // Probe row PC + X2 killer: port changes between resolve and hand-off -> ownership of old URL is nil,
        // so only `required: true` keeps reauthorizeForEngine active and prevents sending the header to the old port.
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let (registry, bridge) = makeRegistry(world: world)
        for engine in [FlayerEngineKind.mpv, .avfoundation] {
            world.set(settingsData: try JSONSerialization.data(withJSONObject: ["infusePort": port]))
            bridge.refresh()
            server.clearRequests()

            try await withPlayer { player in
                player.drives = registry
                player.systemProxyApplies = { _ in false }
                player.willLoadNetworkMedia = { _, _ in
                    server.clearRequests()
                    world.set(settingsData: Data("{\"infusePort\":\(otherPort)}".utf8))
                    bridge.refresh()
                }
                do {
                    try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
                    Issue.record("Open on \(engine) must fail closed after port change between resolve and hand-off")
                } catch is FlayerError {
                }
                #expect(server.requests.isEmpty, "engine \(engine) must send zero requests to the old port after port change")
            }
        }

        // Removing the QuarkFS provider between resolve and hand-off also fails closed on both engines.
        for engine in [FlayerEngineKind.mpv, .avfoundation] {
            let removalWorld = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
            let (removalRegistry, _) = makeRegistry(world: removalWorld)
            server.clearRequests()

            try await withPlayer { player in
                player.drives = removalRegistry
                player.systemProxyApplies = { _ in false }
                player.willLoadNetworkMedia = { _, _ in
                    server.clearRequests()
                    removalRegistry.removeProviders(for: .quarkFS)
                }
                do {
                    try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
                    Issue.record("Open on \(engine) must fail closed after provider removal between resolve and hand-off")
                } catch is FlayerError {
                }
                #expect(server.requests.isEmpty, "engine \(engine) must send zero requests after provider removal")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func healthyQuarkFSBackToBackSeeksBothApplyAndEndAtTheLastWithNoListenerScanBetweenThem() async throws {
        let wav = Self.silentWAV
        let sidecarDone = AsyncStream<Void>.makeStream()
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                // PlaybackCoordinator schedules one asynchronous sidecar-subtitle PROPFIND right after open();
                // signal once its request arrives so its scans finish before we measure the seek window.
                sidecarDone.continuation.finish()
                let empty = #"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"/>"#
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data(empty.utf8))
            }
            return request.path == "/Movies/HealthySeek.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let expectedAuth = Self.basic("quarkuser", world.password)
        let recorded = world.engineListener
        let scans = ReplayCounter()
        let (registry, _) = makeRegistry(world: world) { _ in
            _ = scans.next()
            return [recorded]
        }
        let fileURL = origin.appendingPathComponent("Movies/HealthySeek.wav")

        try await withPlayer { player in
            player.drives = registry
            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            #expect(player.item.stage == .ready)
            var sidecarIterator = sidecarDone.stream.makeAsyncIterator()
            _ = await sidecarIterator.next()
            let scansBeforeSeeks = scans.count
            #expect(scansBeforeSeeks > 0)

            var eventIterator = player.events.makeAsyncIterator()
            player.seek(.absolute(1.0))
            player.seek(.absolute(3.0))

            var applied: [Double] = []
            while let event = await eventIterator.next() {
                switch event {
                case .seeked(let target):
                    applied.append(target)
                    if applied.count == 2 { break }
                case .error(let failure):
                    Issue.record("Unexpected error during healthy QuarkFS seek: \(failure.detail ?? failure.message)")
                    break
                default:
                    continue
                }
                if applied.count == 2 { break }
            }
            #expect(applied.sorted() == [1.0, 3.0],
                    "both back-to-back seeks must complete (paused time-pos below proves 3.0 reached mpv after 1.0)")
            #expect(scans.count == scansBeforeSeeks, "healthy playback seeks must perform zero listener scans")
            let position = try #require(try await player.mpv?.propertyJSON("time-pos").double)
            #expect(abs(position - 3.0) < 0.25, "final position \(position) should match the second seek")
            #expect(server.requests.allSatisfy { $0.header("authorization") == expectedAuth })
        }
    }

    // MARK: 3. Poster frame sampler re-checks ownership right before connecting and between chunks

    @Test func posterByteSourceRechecksOwnershipBeforeFirstConnectAndBetweenChunks() async throws {
        let payload = Data((0..<16).map(UInt8.init))
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/Poster.mp4"
                ? .init(status: 200, headers: ["Content-Type": "video/mp4"], body: payload)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let expectedAuth = Self.basic("quarkuser", world.password)
        let (registry, _) = makeRegistry(world: world)
        let stable = MediaSource(url: origin.appendingPathComponent("Movies/Poster.mp4"), kind: .url)

        // Case A: Takeover happens AFTER resolve succeeded and BEFORE chunk 0 connects.
        let driveID = registry.driveID(of: stable.url)
        let requiresAuth = registry.requiresRequestAuthorization(for: stable.url)
        #expect(requiresAuth)
        let playableA = try await registry.resolve(stable)
        #expect(playableA.headers["Authorization"] == expectedAuth)
        server.clearRequests()

        world.set(listeners: [.init(pid: 9401, path: "/usr/local/bin/other-server", loopbackOnly: true)])
        let bytesA = try #require(RemotePosterByteSource(source: playableA, chunkSize: 4, byteLimit: 16, authorize: { candidate in
            try registry.reauthorize(candidate, for: stable, driveID: driveID, required: requiresAuth)
        }))
        #expect(await bytesA.read(at: 0) == nil)
        #expect(await bytesA.lastFailure == "drive access expired or denied")
        #expect(server.requests.isEmpty, "stranger must receive zero requests before chunk 0")

        // Case B: Chunk 0 succeeds while real engine owns the port; takeover happens BEFORE chunk 1.
        world.set(listeners: [world.engineListener])
        server.clearRequests()
        let playableB = try await registry.resolve(stable)
        server.clearRequests()

        let bytesB = try #require(RemotePosterByteSource(source: playableB, chunkSize: 4, byteLimit: 16, authorize: { candidate in
            try registry.reauthorize(candidate, for: stable, driveID: driveID, required: requiresAuth)
        }))
        let chunk0 = try #require(await bytesB.read(at: 0))
        #expect(chunk0.data == Data([0, 1, 2, 3]))
        #expect(server.requests.count == 1)
        #expect(server.requests.first?.header("authorization") == expectedAuth)

        server.clearRequests()
        world.set(listeners: [.init(pid: 9402, path: "/usr/local/bin/other-server", loopbackOnly: true)])
        #expect(await bytesB.read(at: 4) == nil)
        #expect(await bytesB.lastFailure == "drive access expired or denied")
        #expect(server.requests.isEmpty, "stranger must receive zero requests on subsequent chunk")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func chooseRemoteRechecksOwnershipBeforeConnectingToLoopbackServer() async throws {
        let payload = Data(repeating: 0x41, count: 64 * 1024)
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/Sample.mp4"
                ? .init(status: 200, headers: ["Content-Type": "video/mp4"], body: payload)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let recorded = world.engineListener
        let stranger = QuarkFSBridge.LoopbackListener(pid: 9403, path: "/usr/local/bin/other-server", loopbackOnly: true)
        // Scans 1..3 cover drives.resolve(source): ensureReady, probe authorized(), final authorization().
        // Scan 4 is RemotePosterByteSource's request-time check immediately before chunk 0 connects.
        let scans = ReplayCounter()
        let (registry, _) = makeRegistry(world: world) { _ in
            scans.next() <= 3 ? [recorded] : [stranger]
        }
        var stable = MediaSource(url: origin.appendingPathComponent("Movies/Sample.mp4"), kind: .url)
        stable.driveID = "quarkfs"

        let outcome = await PosterFrameSampler.chooseRemote(from: stable, drives: registry, tools: .locate(), pathAllowsSampling: { true })
        #expect(outcome.choice == nil)
        if case .none(let reason, _) = outcome {
            #expect(reason == "drive access expired or denied")
        } else {
            Issue.record("Expected .none outcome after takeover, got \(outcome)")
        }
        #expect(scans.count >= 4, "chooseRemote must run the request-time check before fetching bytes")
        // Only the single legitimate Range: bytes=0-3 resolve probe while the real engine owned the port.
        #expect(server.requests.count == 1)
        #expect(server.requests.first?.header("range") == "bytes=0-3")
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func chooseRemoteFailsClosedWhenProviderIsRemovedAfterResolve() async throws {
        // X4 killer: removes the QuarkFS provider from the registry at the end of drives.resolve so
        // only `required: true` passed by RemotePosterFrameSampler refuses the byte fetch.
        let payload = Data(repeating: 0x42, count: 64 * 1024)
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/RemovedProvider.mp4"
                ? .init(status: 200, headers: ["Content-Type": "video/mp4"], body: payload)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let recorded = world.engineListener
        let scans = ReplayCounter()
        let registry = RemoteDriveRegistry()
        let bridge = world.makeBridge { _ in
            if scans.next() == 3 { registry.removeProviders(for: .quarkFS) }
            return [recorded]
        }
        let starter = QuarkFSStarter(bridge: bridge, launch: { world.launched() }, timeout: 0.2, interval: 0.01)
        registry.setProviders([bridge.provider(starter: starter)], for: .quarkFS)

        var stable = MediaSource(url: origin.appendingPathComponent("Movies/RemovedProvider.mp4"), kind: .url)
        stable.driveID = "quarkfs"
        let outcome = await PosterFrameSampler.chooseRemote(from: stable, drives: registry, tools: .locate(), pathAllowsSampling: { true })
        #expect(outcome.choice == nil)
        if case .none(let reason, _) = outcome {
            #expect(reason == "drive access expired or denied")
        } else {
            Issue.record("Expected .none outcome after provider removal, got \(outcome)")
        }
        #expect(server.requests.count == 1, "sampler must send zero chunk requests once the provider is removed")
        #expect(server.requests.first?.header("range") == "bytes=0-3")
    }

    // MARK: 4. AI-transcription audio relay re-checks ownership before every upstream request, redirect and resume

    @Test(.timeLimit(.minutes(1)))
    func audioRelayRechecksOwnershipBeforeInitialSubsequentRedirectAndResumeRequests() async throws {
        let wav = Self.silentWAV
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/Track.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let expectedAuth = Self.basic("quarkuser", world.password)
        let (registry, _) = makeRegistry(world: world)
        let stable = MediaSource(url: origin.appendingPathComponent("Movies/Track.wav"), kind: .url)
        let driveID = registry.driveID(of: stable.url)
        let required = registry.requiresRequestAuthorization(for: stable.url)
        #expect(required)

        // Case A: owner changes after a checked resolve and before the relay's first upstream request.
        let playableA = try await registry.resolve(stable)
        #expect(playableA.headers["Authorization"] == expectedAuth)
        server.clearRequests()
        let relayA = try LoopbackAudioRelay(upstream: playableA.url, headers: playableA.headers, authorize: { candidate in
            try registry.reauthorize(candidate, for: stable, driveID: driveID, required: required)
        })
        defer { relayA.close() }
        let endpointA = try await relayA.start()
        world.set(listeners: [.init(pid: 9601, path: "/usr/local/bin/other-server", loopbackOnly: true)])
        let session = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { session.invalidateAndCancel() }
        var reqA = URLRequest(url: endpointA)
        reqA.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        let (_, respA) = try await session.data(for: reqA)
        #expect((respA as? HTTPURLResponse)?.statusCode == 502)
        #expect(relayA.failure == .network)
        #expect(server.requests.isEmpty, "stranger must receive zero requests on initial relay request")

        // Case B: first range request succeeds with header; owner changes before a subsequent range request.
        world.set(listeners: [world.engineListener])
        server.clearRequests()
        let playableB = try await registry.resolve(stable)
        server.clearRequests()
        let relayB = try LoopbackAudioRelay(upstream: playableB.url, headers: playableB.headers, authorize: { candidate in
            try registry.reauthorize(candidate, for: stable, driveID: driveID, required: required)
        })
        defer { relayB.close() }
        let endpointB = try await relayB.start()
        var reqB1 = URLRequest(url: endpointB)
        reqB1.setValue("bytes=0-63", forHTTPHeaderField: "Range")
        let (dataB1, respB1) = try await session.data(for: reqB1)
        #expect((respB1 as? HTTPURLResponse)?.statusCode == 206 && dataB1.count == 64)
        #expect(server.requests.count == 1 && server.requests.first?.header("authorization") == expectedAuth)

        server.clearRequests()
        world.set(listeners: [.init(pid: 9602, path: "/usr/local/bin/other-server", loopbackOnly: true)])
        var reqB2 = URLRequest(url: endpointB)
        reqB2.setValue("bytes=64-127", forHTTPHeaderField: "Range")
        let (_, respB2) = try await session.data(for: reqB2)
        #expect((respB2 as? HTTPURLResponse)?.statusCode == 502)
        #expect(relayB.failure == .network)
        #expect(server.requests.isEmpty, "stranger must receive zero requests on subsequent relay request")

        // Case C: same-origin redirect re-checks ownership before following the redirect.
        let redirectWorld = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let (redirectRegistry, _) = makeRegistry(world: redirectWorld)
        let redirectServer = try LoopbackHTTPServer { request in
            switch request.path {
            case "/Movies/RedirectStart.wav":
                if request.header("range") == "bytes=0-3" {
                    return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                }
                redirectWorld.set(listeners: [.init(pid: 9603, path: "/usr/local/bin/other-server", loopbackOnly: true)])
                return .redirect("/Movies/RedirectTarget.wav", status: 307)
            case "/Movies/RedirectTarget.wav":
                return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
            default:
                return .notFound
            }
        }
        let redirectOrigin = try await redirectServer.start()
        defer { redirectServer.stop() }
        let redirectPort = try #require(redirectOrigin.port)
        redirectWorld.set(settingsData: try JSONSerialization.data(withJSONObject: ["infusePort": redirectPort]))
        let redirectStable = MediaSource(url: redirectOrigin.appendingPathComponent("Movies/RedirectStart.wav"), kind: .url)
        let redirectPlayable = try await redirectRegistry.resolve(redirectStable)
        redirectServer.clearRequests()
        let redirectRelay = try LoopbackAudioRelay(upstream: redirectPlayable.url, headers: redirectPlayable.headers, authorize: { candidate in
            try redirectRegistry.reauthorize(candidate, for: redirectStable, driveID: "quarkfs", required: true)
        })
        defer { redirectRelay.close() }
        let redirectEndpoint = try await redirectRelay.start()
        var reqC = URLRequest(url: redirectEndpoint)
        reqC.setValue("bytes=0-63", forHTTPHeaderField: "Range")
        let (_, respC) = try await session.data(for: reqC)
        #expect((respC as? HTTPURLResponse)?.statusCode == 502)
        #expect(redirectRelay.failure == .network)
        #expect(redirectServer.requests.map(\.path) == ["/Movies/RedirectStart.wav"], "redirect target must receive zero requests after takeover")

        // Case D: truncated upstream triggers Transfer.resume(); takeover before connection drops blocks resume.
        let delivered = AsyncStream<Int>.makeStream()
        let truncHits = ReplayCounter()
        let truncServer = try LoopbackHTTPServer { request in
            guard request.path == "/Movies/Trunc.wav" else { return .notFound }
            if request.header("range") == "bytes=0-3" {
                return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
            }
            let truncate = truncHits.next() == 1 ? 128 : nil
            return .init(status: 200, headers: ["Content-Type": "audio/wav", "ETag": "\"v1\""], body: wav, truncatedAfter: truncate)
        }
        let truncOrigin = try await truncServer.start()
        defer { truncServer.releaseTruncated(); truncServer.stop() }
        let truncPort = try #require(truncOrigin.port)
        let truncWorld = try makeQuarkWorld(port: truncPort, version: "1.1.3", withCredentials: true)
        let (truncRegistry, _) = makeRegistry(world: truncWorld)
        let truncStable = MediaSource(url: truncOrigin.appendingPathComponent("Movies/Trunc.wav"), kind: .url)
        let truncPlayable = try await truncRegistry.resolve(truncStable)
        truncServer.clearRequests()
        let truncRelay = try LoopbackAudioRelay(
            upstream: truncPlayable.url, headers: truncPlayable.headers,
            authorize: { candidate in
                try truncRegistry.reauthorize(candidate, for: truncStable, driveID: "quarkfs", required: true)
            },
            onBodyDelivered: { count in delivered.continuation.yield(count) }
        )
        defer { truncRelay.close() }
        let truncEndpoint = try await truncRelay.start()
        let truncSession = URLSession(configuration: BoundedHTTPTransfer.hardenedConfiguration(timeout: 5))
        defer { truncSession.invalidateAndCancel() }
        let fetchTask = Task { try? await truncSession.data(for: URLRequest(url: truncEndpoint)) }
        var deliveredIterator = delivered.stream.makeAsyncIterator()
        let firstBytes = await deliveredIterator.next()
        #expect((firstBytes ?? 0) > 0)
        truncWorld.set(listeners: [.init(pid: 9604, path: "/usr/local/bin/other-server", loopbackOnly: true)])
        truncServer.releaseTruncated()
        _ = await fetchTask.value
        #expect(truncRelay.failure == .network)
        #expect(truncServer.requests.count == 1, "resume after takeover must send zero requests to stranger")

        // Case E: plain WebDAV drive passes through LoopbackAudioRelay unchanged.
        server.clearRequests()
        let plainProvider = WebDAVDriveProvider(
            id: "webdav:plain", displayName: "Plain WebDAV",
            baseURL: origin.appendingPathComponent("Movies/"),
            credentials: { .init(username: "alice", password: "fixture-password-relay") }
        )
        let plainRegistry = RemoteDriveRegistry()
        plainRegistry.setProviders([plainProvider], for: .webDAV)
        let plainPlayable = try await plainRegistry.resolve(stable)
        server.clearRequests()
        let plainRelay = try LoopbackAudioRelay(upstream: plainPlayable.url, headers: plainPlayable.headers, authorize: { candidate in
            try plainRegistry.reauthorize(candidate, for: stable, driveID: "webdav:plain", required: false)
        })
        defer { plainRelay.close() }
        let plainEndpoint = try await plainRelay.start()
        var reqE = URLRequest(url: plainEndpoint)
        reqE.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        let (dataE, respE) = try await session.data(for: reqE)
        #expect((respE as? HTTPURLResponse)?.statusCode == 206 && dataE.count == 32)
        #expect(server.requests.count == 1 && server.requests.first?.header("authorization") == Self.basic("alice", "fixture-password-relay"))
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func audioExtractorAndPlaybackTranscriptionWireDriveReauthorization() async throws {
        let wav = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Subcase 1 (kills M10 & M11): AudioExtractor forwards `authorize` to LoopbackAudioRelay, and
        // PlaybackCoordinator.transcriptionAuthorizer captures `required: true` before resolving so
        // removing the provider afterwards fails closed with zero upstream requests.
        let sidecarListed1 = AsyncStream<Void>.makeStream()
        let server1 = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND", request.header("depth") == "1" {
                sidecarListed1.continuation.yield(())
                return .notFound
            }
            return request.path == "/Movies/Extract.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin1 = try await server1.start()
        defer { server1.stop() }
        let port1 = try #require(origin1.port)
        let world1 = try makeQuarkWorld(port: port1, version: "1.1.3", withCredentials: true)
        let (registry1, _) = makeRegistry(world: world1)
        let file1 = origin1.appendingPathComponent("Movies/Extract.wav")

        try await withPlayer { player in
            player.drives = registry1
            player.scriptedEngineOpen = { _, _ in }
            var sidecarIt1 = sidecarListed1.stream.makeAsyncIterator()
            try await player.open(.init(source: .url(file1), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt1.next()
            let input = try player.transcriptionInput()
            let authorizer = try #require(try player.transcriptionAuthorizer(for: input))
            let playable = try await player.transcriptionSource(for: input)
            #expect(playable.headers["Authorization"] == Self.basic("quarkuser", world1.password))
            server1.clearRequests()
            registry1.removeProviders(for: .quarkFS)

            let outWav = dir.appendingPathComponent("sub1.wav")
            do {
                try await AudioExtractor(executableURL: ArtworkTestSupport.ffmpeg)
                    .extract(from: playable, to: outWav, duration: 4, authorize: authorizer)
                Issue.record("AudioExtractor must fail closed when drive provider is removed after resolve")
            } catch let error as AudioExtractionError {
                #expect(error == .network)
            }
            #expect(server1.requests.isEmpty, "AudioExtractor relay must send zero requests after provider removal")
        }

        // Subcase 2 (kills M12): end-to-end PlaybackTranscriptionJob wires transcriptionAuthorizer into AudioExtractor.
        let armed = ReplayFlag()
        let sawResolveProbe = ReplayFlag()
        let postResolveScans = ReplayCounter()
        let sidecarListed2 = AsyncStream<Void>.makeStream()
        let server2 = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "1" { sidecarListed2.continuation.yield(()) }
                let body = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"><D:response>\
                <D:href>/Movies/Job.wav</D:href><D:propstat><D:prop><D:resourcetype/>\
                <D:getcontentlength>\(wav.count)</D:getcontentlength></D:prop>\
                <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
                """
                return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data(body.utf8))
            }
            if request.path == "/Movies/Job.wav" {
                if armed.value, request.header("range") == "bytes=0-3" { sawResolveProbe.set() }
                return .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
            }
            return .notFound
        }
        let origin2 = try await server2.start()
        defer { server2.stop() }
        let port2 = try #require(origin2.port)
        let world2 = try makeQuarkWorld(port: port2, version: "1.1.3", withCredentials: true)
        let recorded2 = world2.engineListener
        let stranger2 = QuarkFSBridge.LoopbackListener(pid: 9605, path: "/usr/local/bin/other-server", loopbackOnly: true)
        let (registry2, _) = makeRegistry(world: world2) { _ in
            if sawResolveProbe.value {
                // Scan 1 after the resolve probe is WebDAVDriveProvider.resolve's final authorization;
                // scan 2+ is LoopbackAudioRelay connecting for ffmpeg.
                return postResolveScans.next() == 1 ? [recorded2] : [stranger2]
            }
            return [recorded2]
        }
        let file2 = origin2.appendingPathComponent("Movies/Job.wav")

        try await withPlayer { player in
            player.drives = registry2
            player.scriptedEngineOpen = { _, _ in }
            var sidecarIt2 = sidecarListed2.stream.makeAsyncIterator()
            try await player.open(.init(source: .url(file2), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt2.next()
            // Arm takeover specifically for PlaybackTranscriptionJob's resolve -> LoopbackAudioRelay boundary.
            armed.set()
            server2.clearRequests()

            let input = try player.transcriptionInput()
            let options = TranscriptionPipelineOptions(translates: false, spokenLanguage: "en")
            let job = PlaybackTranscriptionJob(coordinator: player, input: input, speech: UnusedTranscriber(),
                                               engine: .whisper, options: options, scratchParent: dir)
            await job.start(options: options).value
            if case .failed = job.pipeline.state.outcome {
            } else {
                Issue.record("Expected PlaybackTranscriptionJob to fail after takeover, got \(String(describing: job.pipeline.state.outcome))")
            }
            #expect(postResolveScans.count >= 2, "PlaybackTranscriptionJob must invoke LoopbackAudioRelay's request-time reauthorize")
            let gets = server2.requests.filter { $0.method == "GET" }
            #expect(gets.count == 1 && gets.first?.header("range") == "bytes=0-3",
                    "only the pre-takeover resolve probe may reach the server; ffmpeg relay must send zero requests")
        }
    }

    // MARK: 5. Security rules across all reauthorize state transitions

    @Test func reauthorizeEnforcesBothSecurityRulesAcrossTransitions() async throws {
        let world = try makeQuarkWorld(port: 19_201, version: "1.1.3", withCredentials: true)
        let (registry, bridge) = makeRegistry(world: world)
        let stableURL = URL(string: "http://127.0.0.1:19201/Movies/Film.mkv")!
        let stable = MediaSource(url: stableURL, kind: .url)
        var resolved = stable
        resolved.headers["Authorization"] = Self.basic("quarkuser", world.password)
        let expectedAuth = Self.basic("quarkuser", world.password)

        // Healthy 1.1.3+: passes with fresh Authorization.
        let ok = try registry.reauthorize(resolved, for: stable, driveID: "quarkfs", required: true)
        #expect(ok.headers["Authorization"] == expectedAuth)

        // Rule 1 failures: stranger, wildcard, dual 127.0.0.1, no listener, app quit, dead/zombie/reused pid,
        // uninstalled, deleted/malformed creds, changed infusePort, provider removed, provider replaced.
        let strangerCases: [(String, () throws -> Void, String?)] = [
            ("stranger listener", { world.set(listeners: [.init(pid: 9501, path: "/usr/local/bin/stranger")]) }, "quarkfs.portTaken"),
            ("wildcard 0.0.0.0", { world.set(listeners: [.init(pid: 4242, path: world.enginePath, loopbackOnly: false)]) }, "quarkfs.portTaken"),
            ("engine + stranger on 127.0.0.1", { world.set(listeners: [world.engineListener, .init(pid: 9502, path: "/usr/bin/python3")]) }, "quarkfs.portTaken"),
            ("no listener", { world.set(listeners: []) }, "quarkfs.webDAVStopped"),
            ("app quit", { world.set(running: false, listeners: [world.engineListener]) }, "quarkfs.notRunning"),
            ("engine dead", { world.set(running: true, alive: false, listeners: [world.engineListener]) }, "quarkfs.notRunning"),
            ("engine zombie", { world.set(zombie: true, alive: true, listeners: [world.engineListener]) }, "quarkfs.notRunning"),
            ("pid reused (start time differs)", { world.set(start: (999, 999), zombie: false, listeners: [world.engineListener]) }, "quarkfs.notRunning"),
            ("uninstalled", { world.set(installed: false, start: (100, 200), listeners: [world.engineListener]) }, "quarkfs.notInstalled"),
            ("credential file 0644", { world.set(installed: true); try world.writeCredentials(mode: 0o644) }, "quarkfs.needsSetup"),
            ("credential file missing on 1.1.3", { world.removeCredentials() }, "quarkfs.needsSetup"),
            ("downgraded to 1.1.2 with leftover creds and stale record", {
                try world.writeCredentials(); world.removeRecord(); world.set(version: "1.1.2")
            }, "quarkfs.notRunning"),
            ("downgraded to 1.1.2 with deleted creds must not downgrade authenticated resolution", {
                world.removeCredentials(); world.set(version: "1.1.2")
            }, "HTTP 401"),
            ("infusePort changed", {
                try world.writeCredentials(); try world.writeRecord()
                world.set(version: "1.1.3", settingsData: Data("{\"infusePort\":19202}".utf8))
                bridge.refresh()
            }, nil),
        ]

        for (label, mutate, expectedDetail) in strangerCases {
            try mutate()
            do {
                _ = try registry.reauthorize(resolved, for: stable, driveID: "quarkfs", required: true)
                Issue.record("reauthorize must fail closed for: \(label)")
            } catch let error as FlayerError {
                if let expectedDetail {
                    #expect(error.detail == expectedDetail, "case \(label): got \(error.detail ?? "nil")")
                }
            }
        }

        // Provider removed completely from registry -> still fails closed when required == true.
        registry.removeProviders(for: .quarkFS)
        #expect(throws: FlayerError.self) {
            _ = try registry.reauthorize(resolved, for: stable, driveID: "quarkfs", required: true)
        }

        // Provider replaced by a non-request-checked WebDAV provider -> still fails closed when required == true.
        let replacement = WebDAVDriveProvider(id: "webdav:other", displayName: "Other",
                                              baseURL: URL(string: "http://127.0.0.1:19201/")!,
                                              credentials: { .init(username: "other", password: "other-password-0123") })
        registry.setProviders([replacement], for: .webDAV)
        #expect(throws: FlayerError.self) {
            _ = try registry.reauthorize(resolved, for: stable, driveID: "quarkfs", required: true)
        }

        // Legacy 1.1.2: healthy passes without Authorization; stranger fails closed with portTaken.
        let legacyWorld = try makeQuarkWorld(port: 19_203, version: "1.1.2", withCredentials: false)
        let (legacyRegistry, _) = makeRegistry(world: legacyWorld)
        let legacyStable = MediaSource(url: URL(string: "http://127.0.0.1:19203/Movies/Old.mkv")!, kind: .url)
        let legacyOK = try legacyRegistry.reauthorize(legacyStable, for: legacyStable, driveID: "quarkfs", required: true)
        #expect(legacyOK.headers.isEmpty)
        legacyWorld.set(listeners: [.init(pid: 9503, path: "/usr/local/bin/stranger")])
        do {
            _ = try legacyRegistry.reauthorize(legacyStable, for: legacyStable, driveID: "quarkfs", required: true)
            Issue.record("legacy QuarkFS must refuse stranger on reauthorize")
        } catch let error as FlayerError {
            #expect(error.detail == "quarkfs.portTaken")
        }
    }

    // MARK: 6. Hand-off seam after last await (B2-1 / O2) and per-request cache-route reauthorization

    nonisolated private static func davMultistatusFile(href: String, size: Int, etag: String) -> LoopbackHTTPServer.Response {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"><D:response>\
        <D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype/>\
        <D:getcontentlength>\(size)</D:getcontentlength><D:getetag>\(etag)</D:getetag></D:prop>\
        <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
        """
        return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data(xml.utf8))
    }

    nonisolated private static func davMultistatusDirectory(href: String) -> LoopbackHTTPServer.Response {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"><D:response>\
        <D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>\
        <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
        """
        return .init(status: 207, headers: ["Content-Type": "application/xml"], body: Data(xml.utf8))
    }

    @Test(.timeLimit(.minutes(1)))
    func handOffSeamAfterLastAwaitBlocksTakeoverOnBothEngines() async throws {
        let wav = Self.silentWAV
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/HandOffSeam.wav"
                ? .init(status: 200, headers: ["Content-Type": "audio/wav"], body: wav)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let (registry, _) = makeRegistry(world: world)
        let fileURL = origin.appendingPathComponent("Movies/HandOffSeam.wav")

        for engine in [FlayerEngineKind.mpv, .avfoundation] {
            world.set(listeners: [world.engineListener])
            server.clearRequests()

            try await withPlayer { player in
                player.drives = registry
                player.systemProxyApplies = { _ in false }
                var sawWillLoad = false
                var sawWillHandOff = false
                player.willLoadNetworkMedia = { kind, _ in
                    #expect(kind == engine)
                    sawWillLoad = true
                }
                player.willHandOffToEngine = { kind in
                    #expect(kind == engine)
                    #expect(sawWillLoad, "willHandOffToEngine must run after earlier pre-load setup awaits")
                    sawWillHandOff = true
                    server.clearRequests()
                    world.set(listeners: [.init(pid: 9203, path: "/usr/local/bin/other-server", loopbackOnly: true)])
                }

                do {
                    try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
                    Issue.record("Open on \(engine) must fail closed when listener changes inside willHandOffToEngine")
                } catch let error as FlayerError {
                    #expect(error.detail == "quarkfs.portTaken", "engine=\(engine)")
                }
                #expect(sawWillHandOff)
                #expect(server.requests.isEmpty, "engine \(engine) must send zero requests to stranger after last await")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cacheRouteTakeoverBeforeFirstRequestSendsNothingToStrangerAndSurfacesProviderError() async throws {
        let wav = Self.silentWAV
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                return request.header("depth") == "0"
                    ? Self.davMultistatusFile(href: "/Movies/CacheStart.wav", size: wav.count, etag: "\"cs-v1\"")
                    : Self.davMultistatusDirectory(href: "/Movies/")
            }
            if request.path == "/Movies/CacheStart.wav" {
                return .init(status: 200, headers: ["Content-Type": "audio/wav", "ETag": "\"cs-v1\""], body: wav)
            }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let (registry, _) = makeRegistry(world: world)
        let fileURL = origin.appendingPathComponent("Movies/CacheStart.wav")

        // 1. ScriptedEngine reading through the registered cache route: takeover after resolve + PROPFIND, before first cache GET.
        do {
            let dir = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                         capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                         now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })
            try await withPlayer { player in
                player.configuration.persistHistory = true
                player.drives = registry
                player.remoteCache = cache
                var sawCacheAddress = false
                let scripted = ScriptedEngine()
                scripted.onOpen = { media in
                    if RemoteCacheRouting.isCacheAddress(media.url) {
                        sawCacheAddress = true
                        #expect(media.headers.isEmpty, "loopback cache route must never pass Authorization to the engine")
                        server.clearRequests()
                        world.set(listeners: [.init(pid: 9701, path: "/usr/local/bin/stranger", loopbackOnly: true)])
                    }
                }
                player.scriptedEngineOpen = { _, media in try await scripted.open(media) }

                do {
                    try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
                    Issue.record("Cache open followed by direct fallback must fail with provider portTaken error")
                } catch let error as FlayerError {
                    #expect(error.detail == "quarkfs.portTaken")
                }
                await player.waitForRemoteCacheReleases()
                #expect(sawCacheAddress, "open must attempt the cache route first")
                #expect(player.remoteCacheRoute == nil)
                #expect(await cache.registrationCount() == 0, "failed cache route must be unregistered on fallback")
                #expect(server.requests.isEmpty, "zero requests (with or without Authorization) may reach the stranger")
            }
        }

        // 2. Real mpv + real AVFoundation: takeover after cache route registration, before engine connects to cache loopback.
        for engine in [FlayerEngineKind.mpv, .avfoundation] {
            world.set(listeners: [world.engineListener])
            server.clearRequests()
            let dir = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                         capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                         now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })
            try await withPlayer { player in
                player.configuration.persistHistory = true
                player.drives = registry
                player.remoteCache = cache
                player.systemProxyApplies = { _ in false }
                var sawCacheLoopback = false
                player.willLoadNetworkMedia = { _, media in
                    if RemoteCacheRouting.isCacheAddress(media.url) {
                        sawCacheLoopback = true
                        server.clearRequests()
                        world.set(listeners: [.init(pid: 9702, path: "/usr/local/bin/stranger", loopbackOnly: true)])
                    }
                }

                do {
                    try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: engine))
                    Issue.record("Engine \(engine) must fail closed when listener changed before first cache request")
                } catch let error as FlayerError {
                    #expect(error.detail == "quarkfs.portTaken", "engine=\(engine)")
                }
                await player.waitForRemoteCacheReleases()
                #expect(sawCacheLoopback, "engine=\(engine) must attempt the cache route first")
                #expect(player.remoteCacheRoute == nil)
                #expect(await cache.registrationCount() == 0)
                #expect(server.requests.isEmpty, "engine=\(engine) must send zero requests to the stranger")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cacheRouteTakeoverMidPlaybackRefusesNextBlockWritesNothingAndMakesNoRetryStorm() async throws {
        let payload = RemoteCacheWiringTests.payload(0x9182_7364_55aa_11fe, count: 4 * 1024 + 17)
        let force401Once = ReplayFlag()
        let sidecarListed = AsyncStream<Void>.makeStream()
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "0" {
                    return Self.davMultistatusFile(href: "/Movies/MidStream.mkv", size: payload.count, etag: "\"ms-v1\"")
                }
                sidecarListed.continuation.yield(())
                return Self.davMultistatusDirectory(href: "/Movies/")
            }
            if request.path == "/Movies/MidStream.mkv" {
                if force401Once.value {
                    force401Once.clear()
                    return .unauthorized
                }
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"ms-v1\""], body: payload)
            }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let scans = ReplayCounter()
        let (registry, _) = makeRegistry(world: world) { _ in
            _ = scans.next()
            return world.currentListeners
        }
        let fileURL = origin.appendingPathComponent("Movies/MidStream.mkv")
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                     now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })

        try await withPlayer { player in
            player.configuration.persistHistory = true
            player.drives = registry
            player.remoteCache = cache
            let scripted = ScriptedEngine()
            scripted.reads = false
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let route = try #require(player.remoteCacheRoute)
            let local = route.source.url
            let identity = route.identity

            // Block 0 (healthy): carries initial Basic credentials and persists 0..<1024.
            server.clearRequests()
            let b0 = try await RemoteCacheWiringTests.read(local, range: "bytes=0-1023")
            #expect(b0.status == 206 && b0.body == payload.subdata(in: 0..<1024))
            #expect(await cache.coveredRanges(for: identity) == [0..<1024])
            let b0Gets = server.requests.filter { $0.method == "GET" }
            #expect(b0Gets.count == 1 && b0Gets.first?.header("authorization") == Self.basic("quarkuser", world.password))

            // Credential rotation on QuarkFS restart (new password + new engine pid): replaces stored Authorization!
            let rotatedPassword = String(repeating: "nW9_-", count: 8)
            try world.writeCredentials(["username": "rotated", "password": rotatedPassword])
            try world.writeRecord(pid: 4343, start: (300, 400))
            world.set(pid: 4343, start: (300, 400), listeners: [.init(pid: 4343, path: world.enginePath)])
            server.clearRequests()
            let b1 = try await RemoteCacheWiringTests.read(local, range: "bytes=1024-2047")
            #expect(b1.status == 206 && b1.body == payload.subdata(in: 1024..<2048))
            #expect(await cache.coveredRanges(for: identity) == [0..<2048])
            let b1Gets = server.requests.filter { $0.method == "GET" }
            #expect(b1Gets.count == 1 && b1Gets.first?.header("authorization") == Self.basic("rotated", rotatedPassword),
                    "per-request hook must replace the stored Authorization header with fresh credentials")

            // Mid-playback takeover: uncached block request before head answers 502, writes nothing, makes 1 scan & 0 upstream requests (no 401 refresh, no openRaw retry storm).
            world.set(listeners: [.init(pid: 9703, path: "/usr/local/bin/stranger", loopbackOnly: true)])
            server.clearRequests()
            scans.reset()
            let refusedHead = try await RemoteCacheWiringTests.read(local, range: "bytes=2048-3071")
            #expect(refusedHead.status == 502 && refusedHead.body.isEmpty)
            #expect(server.requests.isEmpty, "zero requests (and no refresh resolve) may reach stranger on mid-playback takeover")
            #expect(await cache.coveredRanges(for: identity) == [0..<2048], "nothing may be written when authorization fails")
            #expect(scans.count == 1, "refused block must fail once with no retry storm")

            // Mid-stream takeover across a cached-to-uncached boundary (1024..<3072): cached 1024..<2048 delivers, then 2048..<3072 refuses and closes connection cleanly with nothing written.
            scans.reset()
            let midStream = try await RemoteCacheWiringTests.read(local, range: "bytes=1024-3071")
            #expect(midStream.status == 206 && midStream.body == payload.subdata(in: 1024..<2048))
            #expect(server.requests.isEmpty)
            #expect(await cache.coveredRanges(for: identity) == [0..<2048])
            #expect(scans.count == 1)

            // Restore legitimate QuarkFS listener, trigger one genuine upstream 401 so the refresh closure runs,
            // verify the refreshed upstream succeeds AND still carries the per-request authorize hook on the next block!
            world.set(listeners: [.init(pid: 4343, path: world.enginePath)])
            force401Once.set()
            server.clearRequests()
            let b2 = try await RemoteCacheWiringTests.read(local, range: "bytes=2048-3071")
            #expect(b2.status == 206 && b2.body == payload.subdata(in: 2048..<3072))
            #expect(await cache.coveredRanges(for: identity) == [0..<3072])
            // Now takeover AFTER the refreshed upstream is stored in `renewals`: block 3 must still be refused by the carried hook!
            world.set(listeners: [.init(pid: 9704, path: "/usr/local/bin/stranger", loopbackOnly: true)])
            server.clearRequests()
            let afterRefreshTakeover = try await RemoteCacheWiringTests.read(local, range: "bytes=3072-4095")
            #expect(afterRefreshTakeover.status == 502 && afterRefreshTakeover.body.isEmpty)
            #expect(server.requests.isEmpty, "refreshed upstream in renewals must carry the per-request authorize hook")
            #expect(await cache.coveredRanges(for: identity) == [0..<3072])

            player.close()
            await player.waitForRemoteCacheReleases()
        }

        // Direct transport proof: returning nil or empty when the route had an Authorization header throws .unauthorized (never downgrades).
        var wireHits = 0
        let transport = RemoteCacheHTTPTransport { _ in
            wireHits += 1
            throw RemoteCacheFetchError.upstream
        }
        let target = URL(string: "http://127.0.0.1:\(port)/Movies/MidStream.mkv")!
        let nilHookUpstream = RemoteCacheUpstream(url: target, headers: ["Authorization": "Basic Zml4dHVyZQ=="], authorize: { _ in nil })
        await #expect(throws: RemoteCacheFetchError.unauthorized) {
            _ = try await transport.open(nilHookUpstream, method: "GET", range: "bytes=0-15")
        }
        #expect(wireHits == 0, "nil return from authorize on an authenticated route must fail closed before sending")
    }

    @Test(.timeLimit(.minutes(1)))
    func healthyQuarkFSPlaybackThroughCacheReopensWithoutBodyRequestsAndScansOncePerBlockOffMain() async throws {
        // 5 blocks of 1024 B (4 full + 19 B tail = 4115 B).
        let payload = RemoteCacheWiringTests.payload(0x4455_6677_8899_aabb, count: 4 * 1024 + 19)
        let sidecarListed = AsyncStream<Void>.makeStream()
        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "0" {
                    return Self.davMultistatusFile(href: "/Movies/Healthy.mkv", size: payload.count, etag: "\"hq-v1\"")
                }
                sidecarListed.continuation.yield(())
                return Self.davMultistatusDirectory(href: "/Movies/")
            }
            if request.path == "/Movies/Healthy.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"hq-v1\""], body: payload)
            }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let scans = ReplayCounter()
        let mainThreadScans = ReplayCounter()
        let (registry, _) = makeRegistry(world: world) { _ in
            if Thread.isMainThread { _ = mainThreadScans.next() }
            _ = scans.next()
            return world.currentListeners
        }
        let fileURL = origin.appendingPathComponent("Movies/Healthy.mkv")
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cacheRoot = dir.appendingPathComponent("RemoteBytes", isDirectory: true)

        func makeCache() -> RemoteMediaCache {
            RemoteMediaCache(root: cacheRoot, capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                             now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })
        }

        try await withPlayer { player in
            player.configuration.persistHistory = true
            player.drives = registry
            let firstCache = makeCache()
            player.remoteCache = firstCache
            let scripted = ScriptedEngine()
            scripted.reads = false
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }

            // First open: drain the async sidecar PROPFIND, then read all 5 blocks through the cache route.
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()
            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let firstRoute = try #require(player.remoteCacheRoute)
            #expect(RemoteCacheRouting.isCacheAddress(firstRoute.source.url))
            scans.reset()
            mainThreadScans.reset()
            server.clearRequests()

            let firstRead = try await RemoteCacheWiringTests.read(firstRoute.source.url, range: nil)
            #expect(firstRead.status == 200 && firstRead.body == payload)
            #expect(await firstCache.coveredRanges(for: firstRoute.identity) == [0..<Int64(payload.count)])
            let bodyGets = server.requests.filter { $0.method == "GET" }
            #expect(bodyGets.count == 1, "5 blocks of 1024 B must stream in 1 open-ended run GET on first open")
            #expect(bodyGets.allSatisfy { $0.header("authorization") == Self.basic("quarkuser", world.password) })
            #expect(scans.count == 5, "expected 1 listener scan per block boundary (open + 4 boundaries = 5 scans for 5 blocks), got \(scans.count)")
            #expect(mainThreadScans.count == 0, "per-request cache reauthorization must never run on the main thread")

            player.close()
            await player.waitForRemoteCacheReleases()

            // Second open on a fresh RemoteMediaCache over the same folder: reads to the end with ZERO upstream body requests and ZERO body scans!
            let secondCache = makeCache()
            player.remoteCache = secondCache
            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let secondRoute = try #require(player.remoteCacheRoute)
            scans.reset()
            mainThreadScans.reset()
            server.clearRequests()

            let secondRead = try await RemoteCacheWiringTests.read(secondRoute.source.url, range: nil)
            #expect(secondRead.status == 200 && secondRead.body == payload)
            #expect(server.requests.isEmpty, "second open of cached QuarkFS file must make zero upstream body requests")
            #expect(scans.count == 0, "cached blocks on disk must require zero listener scans")
            #expect(mainThreadScans.count == 0)

            player.close()
            await player.waitForRemoteCacheReleases()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func plainWebDAVAndPikPakDrivesThroughCacheCarryNoPerRequestHookAndKeepExactRequestCounts() async throws {
        let payload = RemoteCacheWiringTests.payload(0x1357_2468_ace0_bdf1, count: 2 * 1024 + 11)
        let cdnServer = try LoopbackHTTPServer { request in
            request.path == "/signed/Episode.mkv"
                ? .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"cdn-v1\""], body: payload)
                : .notFound
        }
        let cdnOrigin = try await cdnServer.start()
        defer { cdnServer.stop() }

        let sidecarListed = AsyncStream<String>.makeStream()
        let davServer = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "0" {
                    return Self.davMultistatusFile(href: request.path, size: payload.count, etag: "\"dav-v1\"")
                }
                sidecarListed.continuation.yield(request.path)
                return Self.davMultistatusDirectory(href: request.path)
            }
            switch request.path {
            case "/plain/Episode.mkv":
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"dav-v1\""], body: payload)
            case "/pikpak/Episode.mkv":
                let target = cdnOrigin.appendingPathComponent("signed/Episode.mkv").absoluteString + "?expires=1900000120"
                return .redirect(target, status: 302)
            default:
                return .notFound
            }
        }
        let davOrigin = try await davServer.start()
        defer { davServer.stop() }

        let plainProvider = WebDAVDriveProvider(
            id: "webdav:plain", displayName: "Plain WebDAV",
            baseURL: davOrigin.appendingPathComponent("plain/"),
            credentials: { .init(username: "alice", password: "fixture-password-plain") }
        )
        let pikPakProvider = WebDAVDriveProvider(
            id: "webdav:pikpak", displayName: "PikPak",
            baseURL: davOrigin.appendingPathComponent("pikpak/"),
            credentials: { .init(username: "pikuser", password: "fixture-password-pikpak") }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([plainProvider, pikPakProvider], for: .webDAV)

        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                     now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })

        try await withPlayer { player in
            var clock = Date(timeIntervalSince1970: 1_900_000_000)
            player.configuration.persistHistory = true
            player.drives = registry
            player.driveResolutionCache = DriveResolutionCache(now: { clock })
            player.remoteCache = cache
            let scripted = ScriptedEngine()
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            // Plain WebDAV: no authorize closure, 1 resolve GET + 1 open-ended run GET on first open, 0 GETs on reopen within 30 s.
            let plainFile = davOrigin.appendingPathComponent("plain/Episode.mkv")
            try await player.open(.init(source: .url(plainFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let plainRoute = try #require(player.remoteCacheRoute)
            #expect(plainRoute.main.upstream.authorize == nil, "plain WebDAV must not carry a per-request authorize closure")
            #expect(scripted.bodies.last == payload)
            let plainFirstGets = davServer.requests.filter { $0.method == "GET" }
            #expect(plainFirstGets.count == 2, "expected 1 resolve probe + 1 open-ended run GET, got \(plainFirstGets.count)")
            #expect(plainFirstGets.allSatisfy { $0.header("authorization") == Self.basic("alice", "fixture-password-plain") })
            player.close()
            await player.waitForRemoteCacheReleases()

            davServer.clearRequests()
            clock.addTimeInterval(5)
            try await player.open(.init(source: .url(plainFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(scripted.bodies.last == payload)
            #expect(davServer.requests.filter { $0.method == "GET" }.isEmpty,
                    "reopen of cached plain WebDAV within 30 s must issue zero resolve or body GETs")
            player.close()
            await player.waitForRemoteCacheReleases()

            // PikPak-style redirect drive: no authorize closure, 1 open-ended CDN run GET (no Authorization) on first open, 0 GETs on reopen.
            davServer.clearRequests()
            cdnServer.clearRequests()
            let pikPakFile = davOrigin.appendingPathComponent("pikpak/Episode.mkv")
            try await player.open(.init(source: .url(pikPakFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let pikPakRoute = try #require(player.remoteCacheRoute)
            #expect(pikPakRoute.main.upstream.authorize == nil, "PikPak-style drive must not carry a per-request authorize closure")
            #expect(scripted.bodies.last == payload)
            #expect(davServer.requests.filter { $0.method == "GET" }.count == 1)
            #expect(cdnServer.requests.count == 1 && cdnServer.requests.allSatisfy { $0.header("authorization") == nil })
            player.close()
            await player.waitForRemoteCacheReleases()

            davServer.clearRequests()
            cdnServer.clearRequests()
            clock.addTimeInterval(5)
            try await player.open(.init(source: .url(pikPakFile), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(scripted.bodies.last == payload)
            #expect(davServer.requests.filter { $0.method == "GET" }.isEmpty)
            #expect(cdnServer.requests.isEmpty, "reopen of cached PikPak-style file must issue zero CDN requests")
            player.close()
            await player.waitForRemoteCacheReleases()
        }
    }

    @Test(.enabled(if: ArtworkTestSupport.hasFFmpeg), .timeLimit(.minutes(1)))
    func transcriptionThroughCacheRouteReusesCachedBytesAndRechecksUncachedFetchesAndDirectFallback() async throws {
        let wav = Self.silentWAV
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let armed = ReplayFlag()
        let sawResolveProbe = ReplayFlag()
        let postResolveScans = ReplayCounter()
        let mainThreadScans = ReplayCounter()
        let sidecarListed = AsyncStream<Void>.makeStream()

        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "0" {
                    return Self.davMultistatusFile(href: "/Movies/CacheTrans.wav", size: wav.count, etag: "\"ct-v1\"")
                }
                sidecarListed.continuation.yield(())
                return Self.davMultistatusDirectory(href: "/Movies/")
            }
            if request.path == "/Movies/CacheTrans.wav" {
                if armed.value, request.header("range") == "bytes=0-3" { sawResolveProbe.set() }
                return .init(status: 200, headers: ["Content-Type": "audio/wav", "ETag": "\"ct-v1\""], body: wav)
            }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let recorded = world.engineListener
        let stranger = QuarkFSBridge.LoopbackListener(pid: 9801, path: "/usr/local/bin/other-server", loopbackOnly: true)
        let (registry, _) = makeRegistry(world: world) { _ in
            if Thread.isMainThread { _ = mainThreadScans.next() }
            if sawResolveProbe.value {
                // Scan 1 after the resolve probe is transcriptionSource's final resolve check;
                // Scan 2+ are the cache transport hook (and AudioExtractor's direct-fallback relay authorizer).
                return postResolveScans.next() == 1 ? [recorded] : [stranger]
            }
            return world.currentListeners
        }
        let fileURL = origin.appendingPathComponent("Movies/CacheTrans.wav")
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 1 << 20, blockSize: 16 * 1024, minimumFreeSpace: 1024,
                                     now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })

        try await withPlayer { player in
            player.configuration.persistHistory = true
            player.drives = registry
            player.remoteCache = cache
            let scripted = ScriptedEngine()
            scripted.reads = false
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            // Subcase A: item opened with active cacheRoute (0 bytes cached yet); takeover occurs right after
            // transcriptionSource resolves -> cache transport hook refuses (502), AudioExtractor falls back to
            // direct relay, and LoopbackAudioRelay's authorizer ALSO refuses -> zero requests reach the stranger!
            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            #expect(player.remoteCacheRoute != nil)
            armed.set()
            server.clearRequests()

            let input = try player.transcriptionInput()
            let options = TranscriptionPipelineOptions(translates: false, spokenLanguage: "en")
            let failedJob = PlaybackTranscriptionJob(coordinator: player, input: input, speech: RecordingCueTranscriber(),
                                                     engine: .whisper, options: options, scratchParent: dir)
            await failedJob.start(options: options).value
            if case .failed = failedJob.pipeline.state.outcome {
            } else {
                Issue.record("Expected cached-route PlaybackTranscriptionJob to fail after takeover")
            }
            // Scan 1 = resolve; Scan 2 = cache transport hook; Scan 3 = direct fallback LoopbackAudioRelay!
            #expect(postResolveScans.count >= 3,
                    "both the cache transport hook and the direct-fallback relay authorizer must run (got \(postResolveScans.count))")
            #expect(mainThreadScans.count == 0)
            let failedGets = server.requests.filter { $0.method == "GET" }
            #expect(failedGets.count == 1 && failedGets.first?.header("range") == "bytes=0-3",
                    "only the pre-takeover resolve probe may reach the server; zero extraction requests may reach stranger")

            // Subcase B: healthy extraction through cacheRoute fetches uncached blocks with per-request checks,
            // and a second extraction of the now-cached file reads from disk with zero upstream body GETs.
            armed.clear()
            sawResolveProbe.clear()
            world.set(listeners: [recorded])
            server.clearRequests()

            let healthyJob1 = PlaybackTranscriptionJob(coordinator: player, input: input, speech: RecordingCueTranscriber(),
                                                       engine: .whisper, options: options, scratchParent: dir)
            await healthyJob1.start(options: options).value
            #expect(healthyJob1.pipeline.state.outcome == .finished)
            #expect(await cache.coveredRanges(for: try #require(player.remoteCacheRoute?.identity)) == [0..<Int64(wav.count)])
            #expect(mainThreadScans.count == 0)

            server.clearRequests()
            let healthyJob2 = PlaybackTranscriptionJob(coordinator: player, input: input, speech: RecordingCueTranscriber(),
                                                       engine: .whisper, options: options, scratchParent: dir)
            await healthyJob2.start(options: options).value
            #expect(healthyJob2.pipeline.state.outcome == .finished)
            let secondJobBodyGets = server.requests.filter { $0.method == "GET" && $0.header("range") != "bytes=0-3" }
            #expect(secondJobBodyGets.isEmpty, "second transcription through warm cacheRoute must make zero upstream body GETs")

            player.close()
            await player.waitForRemoteCacheReleases()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cacheRouteSameOriginRedirectReauthorizesEveryHopAndBlocksTakeoverAfter307() async throws {
        let payload = RemoteCacheWiringTests.payload(0x2468_ace0_1357_9bdf, count: 2 * 1024)
        let redirectArmed = ReplayFlag()
        let rotateOn307 = ReplayFlag()
        let takeoverOn307 = ReplayFlag()
        let afterTakeover = ReplayFlag()
        let postTakeoverLock = NSLock()
        var postTakeoverRequests: [LoopbackHTTPServer.Request] = []
        let sidecarListed = AsyncStream<Void>.makeStream()
        let rotatedPassword = String(repeating: "hP1_-", count: 8)
        let worldHolder = LockedBox<ReplayQuarkWorld?>(nil)

        let server = try LoopbackHTTPServer { request in
            if afterTakeover.value {
                postTakeoverLock.withLock { postTakeoverRequests.append(request) }
            }
            if request.method == "PROPFIND" {
                if request.header("depth") == "0" {
                    return Self.davMultistatusFile(href: "/Movies/Redirect.mkv", size: payload.count, etag: "\"redir-v1\"")
                }
                sidecarListed.continuation.yield(())
                return Self.davMultistatusDirectory(href: "/Movies/")
            }
            if request.path == "/Movies/Redirect.mkv" {
                guard redirectArmed.value else {
                    return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"redir-v1\""], body: payload)
                }
                if let world = worldHolder.value {
                    if rotateOn307.value {
                        rotateOn307.clear()
                        try? world.writeCredentials(["username": "hop1-user", "password": rotatedPassword])
                        try? world.writeRecord(pid: 4444, start: (500, 600))
                        world.set(pid: 4444, start: (500, 600), listeners: [.init(pid: 4444, path: world.enginePath)])
                    }
                    if takeoverOn307.value {
                        takeoverOn307.clear()
                        world.set(listeners: [.init(pid: 9851, path: "/usr/local/bin/stranger", loopbackOnly: true)])
                        afterTakeover.set()
                    }
                }
                return .redirect("/Movies/RedirectTarget.mkv", status: 307)
            }
            if request.path == "/Movies/RedirectTarget.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"redir-v1\""], body: payload)
            }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        worldHolder.value = world
        let initialAuth = Self.basic("quarkuser", world.password)
        let rotatedAuth = Self.basic("hop1-user", rotatedPassword)
        let scans = ReplayCounter()
        let (registry, _) = makeRegistry(world: world) { _ in
            _ = scans.next()
            return world.currentListeners
        }
        let fileURL = origin.appendingPathComponent("Movies/Redirect.mkv")
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                     now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })

        try await withPlayer { player in
            player.configuration.persistHistory = true
            player.drives = registry
            player.remoteCache = cache
            let scripted = ScriptedEngine()
            scripted.reads = false
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let route = try #require(player.remoteCacheRoute)
            let local = route.source.url
            let identity = route.identity

            // (c) Healthy same-origin 307 with credential rotation inside the 307 handler:
            // exactly 2 ownership scans (hop 0 + hop 1), and hop 1 carries the freshly rotated header.
            redirectArmed.set()
            rotateOn307.set()
            server.clearRequests()
            scans.reset()
            let b0 = try await RemoteCacheWiringTests.read(local, range: "bytes=0-1023")
            #expect(b0.status == 206 && b0.body == payload.subdata(in: 0..<1024))
            #expect(await cache.coveredRanges(for: identity) == [0..<1024])
            #expect(scans.count == 2, "healthy same-origin 307 must run exactly 2 ownership scans (got \(scans.count))")
            let healthyGets = server.requests.filter { $0.method == "GET" }
            #expect(healthyGets.count == 2)
            #expect(healthyGets.first?.path == "/Movies/Redirect.mkv" && healthyGets.first?.header("authorization") == initialAuth)
            #expect(healthyGets.last?.path == "/Movies/RedirectTarget.mkv" && healthyGets.last?.header("authorization") == rotatedAuth,
                    "hop 1 after same-origin 307 must carry fresh rotated Authorization")

            // (b) Listener takeover inside the same-origin 307 handler:
            // loopback read answers 502, stranger sees zero requests after the 307 (with or without Authorization),
            // and nothing from block 1 is written to the cache.
            takeoverOn307.set()
            server.clearRequests()
            scans.reset()
            let refused = try await RemoteCacheWiringTests.read(local, range: "bytes=1024-2047")
            #expect(refused.status == 502 && refused.body.isEmpty)
            #expect(scans.count == 2, "hop 0 + refused hop 1 must perform 2 scans with no retry storm (got \(scans.count))")
            let leakedToStranger = postTakeoverLock.withLock { postTakeoverRequests }
            #expect(leakedToStranger.isEmpty, "stranger must receive zero requests after the 307 (with or without Authorization)")
            #expect(server.requests.filter { $0.path == "/Movies/RedirectTarget.mkv" }.isEmpty)
            #expect(await cache.coveredRanges(for: identity) == [0..<1024], "nothing may be written to cache when hop 1 is refused")

            player.close()
            await player.waitForRemoteCacheReleases()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func keptAlivePooledConnectionReauthorizesEveryRequestOnReusedSocket() async throws {
        let payload = RemoteCacheWiringTests.payload(0x7788_99aa_bbcc_ddee, count: 3 * 1024)
        let sidecarListed = AsyncStream<Void>.makeStream()
        let server = try LoopbackHTTPServer(keepAlive: true) { request in
            if request.method == "PROPFIND" {
                if request.header("depth") == "0" {
                    return Self.davMultistatusFile(href: "/Movies/KeepAlive.mkv", size: payload.count, etag: "\"ka-v1\"")
                }
                sidecarListed.continuation.yield(())
                return Self.davMultistatusDirectory(href: "/Movies/")
            }
            if request.path == "/Movies/KeepAlive.mkv" {
                return .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"ka-v1\""], body: payload)
            }
            return .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let initialAuth = Self.basic("quarkuser", world.password)
        let rotatedPassword = String(repeating: "kA2_-", count: 8)
        let rotatedAuth = Self.basic("ka-rotated", rotatedPassword)
        let scans = ReplayCounter()
        let (registry, _) = makeRegistry(world: world) { _ in
            _ = scans.next()
            return world.currentListeners
        }
        let fileURL = origin.appendingPathComponent("Movies/KeepAlive.mkv")
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                     now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })

        try await withPlayer { player in
            player.configuration.persistHistory = true
            player.drives = registry
            player.remoteCache = cache
            let scripted = ScriptedEngine()
            scripted.reads = false
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }
            var sidecarIt = sidecarListed.stream.makeAsyncIterator()

            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            _ = await sidecarIt.next()
            let route = try #require(player.remoteCacheRoute)
            let local = route.source.url
            let identity = route.identity

            // Request 1 on the pooled session opens 1 HTTP/1.1 keep-alive connection.
            server.clearRequests()
            server.clearAcceptedConnections()
            scans.reset()
            let b0 = try await RemoteCacheWiringTests.read(local, range: "bytes=0-1023")
            #expect(b0.status == 206 && b0.body == payload.subdata(in: 0..<1024))
            #expect(server.acceptedConnections == 1)
            #expect(scans.count == 1)

            // Rotate QuarkFS credentials, then issue Request 2 over the SAME kept-alive socket (`acceptedConnections == 1`).
            try world.writeCredentials(["username": "ka-rotated", "password": rotatedPassword])
            try world.writeRecord(pid: 4545, start: (700, 800))
            world.set(pid: 4545, start: (700, 800), listeners: [.init(pid: 4545, path: world.enginePath)])
            scans.reset()
            let b1 = try await RemoteCacheWiringTests.read(local, range: "bytes=1024-2047")
            #expect(b1.status == 206 && b1.body == payload.subdata(in: 1024..<2048))
            #expect(server.acceptedConnections == 1, "second block request must reuse the pooled keep-alive socket")
            #expect(scans.count == 1, "reused pooled connection must still run ownership scan before sending")
            let gets = server.requests.filter { $0.method == "GET" }
            #expect(gets.count == 2)
            #expect(gets.first?.header("authorization") == initialAuth)
            #expect(gets.last?.header("authorization") == rotatedAuth,
                    "later request on a pooled keep-alive connection must carry freshly re-authorised credentials")
            #expect(await cache.coveredRanges(for: identity) == [0..<2048])

            // Takeover while the pooled keep-alive socket is still warm: Request 3 must fail closed before writing to that socket.
            world.set(listeners: [.init(pid: 9852, path: "/usr/local/bin/stranger", loopbackOnly: true)])
            server.clearRequests()
            server.clearAcceptedConnections()
            scans.reset()
            let refused = try await RemoteCacheWiringTests.read(local, range: "bytes=2048-3071")
            #expect(refused.status == 502 && refused.body.isEmpty)
            #expect(scans.count == 1)
            #expect(server.requests.isEmpty, "warm keep-alive socket must receive zero requests after takeover")
            #expect(server.acceptedConnections == 0)
            #expect(await cache.coveredRanges(for: identity) == [0..<2048])

            player.close()
            await player.waitForRemoteCacheReleases()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func passthroughProviderReturningCandidateUnchangedNeverSendsPlaceholderHeader() async throws {
        let payload = RemoteCacheWiringTests.payload(0x55aa_33cc_0f0f_f0f0, count: 1024)
        let server = try LoopbackHTTPServer { request in
            request.path == "/Movies/Pass.mkv"
                ? .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"pt-v1\""], body: payload)
                : .notFound
        }
        let origin = try await server.start()
        defer { server.stop() }
        let seenCandidates = LockedBox<[[String: String]]>([])
        let provider = PassthroughTestDriveProvider(
            baseURL: origin,
            payloadSize: Int64(payload.count),
            initialAuthorization: Self.basic("ptuser", "fixture-secret-012345"),
            onReauthorize: { candidate in
                seenCandidates.withLock { $0.append(candidate.headers) }
            }
        )
        let registry = RemoteDriveRegistry()
        registry.setProviders([provider], for: .quarkFS)
        let fileURL = origin.appendingPathComponent("Movies/Pass.mkv")
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 1 << 20, blockSize: 1024, minimumFreeSpace: 1024,
                                     now: { Date(timeIntervalSince1970: 1_900_000_000) }, freeSpace: { _ in 1 << 30 }, clock: { 0 })

        try await withPlayer { player in
            player.configuration.persistHistory = true
            player.drives = registry
            player.remoteCache = cache
            let scripted = ScriptedEngine()
            scripted.reads = false
            player.scriptedEngineOpen = { _, media in try await scripted.open(media) }

            try await player.open(.init(source: .url(fileURL), autoplay: false, enginePreference: .mpv))
            let route = try #require(player.remoteCacheRoute)
            seenCandidates.value = []
            server.clearRequests()

            let read = try await RemoteCacheWiringTests.read(route.source.url, range: "bytes=0-15")
            #expect(read.status == 502 && read.body.isEmpty,
                    "a provider returning candidate unchanged on an authenticated route must fail closed instead of sending a placeholder")
            #expect(seenCandidates.value == [[:]], "candidate passed into reauthorize must carry no placeholder Authorization header")
            #expect(server.requests.isEmpty, "zero upstream requests (and never 'Authorization: present') may be sent")

            player.close()
            await player.waitForRemoteCacheReleases()
        }

        // Also verify WebDAVDriveProvider preserves its no-downgrade rule via `hadAuthorization: true` when candidate.headers is empty.
        let port = try #require(origin.port)
        let world = try makeQuarkWorld(port: port, version: "1.1.3", withCredentials: true)
        let (quarkRegistry, _) = makeRegistry(world: world)
        let stable = MediaSource(url: fileURL, kind: .url)
        let emptyCandidate = MediaSource(url: fileURL, kind: .url)
        world.removeCredentials()
        world.set(version: "1.1.2")
        #expect(throws: FlayerError.self) {
            _ = try quarkRegistry.reauthorize(emptyCandidate, for: stable, driveID: "quarkfs", required: true, hadAuthorization: true)
        }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { self.storage = value }
    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

private struct PassthroughTestDriveProvider: RemoteDriveProvider {
    let id = "test:passthrough"
    let displayName = "Passthrough Test Drive"
    let baseURL: URL
    let payloadSize: Int64
    let initialAuthorization: String
    let onReauthorize: @Sendable (MediaSource) -> Void

    var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: baseURL) }
    var requiresRequestAuthorization: Bool { true }

    func ownership(of url: URL) -> Int? {
        WebDAVClient.isInside(url, base: baseURL) ? 1 : nil
    }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { MediaSource(url: entry.url, kind: .url) }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.resourceUnavailable) }

    func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        RemoteDriveVersion(size: payloadSize, etag: "\"pt-v1\"", modified: nil)
    }

    func resolve(_ source: MediaSource) async throws -> MediaSource {
        var resolved = source
        resolved.headers["Authorization"] = initialAuthorization
        return resolved
    }

    func reauthorize(_ resolved: MediaSource, for stable: MediaSource) throws -> MediaSource {
        onReauthorize(resolved)
        return resolved
    }
}

private final class ReplayCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    func reset() { lock.lock(); value = 0; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

private final class ReplayFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    func clear() { lock.lock(); flag = false; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

private final class UnusedTranscriber: AITranscriber {
    let identifier = "test.unused"
    let displayName = "Unused"
    let isAvailable = true
    func transcribe(mediaURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] { [] }
    func transcribe(audioURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] { [] }
    func cancel() {}
}

private final class RecordingCueTranscriber: AITranscriber {
    let identifier = "test.recording-cue"
    let displayName = "RecordingCue"
    let isAvailable = true
    func transcribe(mediaURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        [.init(id: 1, start: 0, end: 1, text: "fixture")]
    }
    func transcribe(audioURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        [.init(id: 1, start: 0, end: 1, text: "fixture")]
    }
    func cancel() {}
}

private final class ReplayQuarkWorld: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var _installed = true, _running = true, _pid: Int32 = 4242
    private var _path: String?
    private var _start: (UInt64, UInt64) = (100, 200), _zombie = false, _alive = true
    private var _version: String?
    private var _listeners: [QuarkFSBridge.LoopbackListener] = []
    private var _settingsData: Data?
    private var _launches = 0

    var bundle: URL { directory.appendingPathComponent("QuarkFS.app", isDirectory: true) }
    var enginePath: String { bundle.appendingPathComponent("Contents/Resources/Engine/rclone").path }
    var engineListener: QuarkFSBridge.LoopbackListener { .init(pid: 4242, path: enginePath) }
    var currentListeners: [QuarkFSBridge.LoopbackListener] { lock.lock(); defer { lock.unlock() }; return _listeners }
    let password = String(repeating: "rT7_-", count: 8)

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-t17-quark-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func set(installed: Bool? = nil, version: String?? = nil, running: Bool? = nil, pid: Int32? = nil, path: String? = nil,
             start: (UInt64, UInt64)? = nil, zombie: Bool? = nil, alive: Bool? = nil,
             listeners: [QuarkFSBridge.LoopbackListener]? = nil, settingsData: Data?? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let installed { _installed = installed }
        if let version { _version = version }
        if let running { _running = running }; if let pid { _pid = pid }
        if let path { _path = path }; if let start { _start = start }; if let zombie { _zombie = zombie }; if let alive { _alive = alive }
        if let listeners { _listeners = listeners }
        if let settingsData { _settingsData = settingsData }
    }

    func launched() { lock.lock(); _launches += 1; lock.unlock() }

    var credentialsURL: URL { directory.appendingPathComponent("WebDAV-Credentials.json") }
    var recordURL: URL { directory.appendingPathComponent("Runtime/WebDAV-engine.json") }

    func writeCredentials(_ object: [String: Any]? = nil, mode: mode_t = 0o600) throws {
        try? FileManager.default.removeItem(at: credentialsURL)
        try JSONSerialization.data(withJSONObject: object ?? ["username": "quarkuser", "password": password]).write(to: credentialsURL)
        chmod(credentialsURL.path, mode)
    }

    func removeCredentials() { try? FileManager.default.removeItem(at: credentialsURL) }

    func writeRecord(mode: mode_t = 0o600, pid: Int32? = nil, start: (UInt64, UInt64) = (100, 200)) throws {
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: recordURL)
        try JSONSerialization.data(withJSONObject: ["pid": Int(pid ?? 4242), "startSeconds": start.0, "startMicroseconds": start.1]).write(to: recordURL)
        chmod(recordURL.path, mode)
    }

    func removeRecord() { try? FileManager.default.removeItem(at: recordURL) }

    func makeBridge(listeners: (@Sendable (Int) -> [QuarkFSBridge.LoopbackListener])? = nil) -> QuarkFSBridge {
        QuarkFSBridge(credentialsURL: credentialsURL, settingsDomain: "flayer.tests.quarkfs.unused",
                      installedApplication: { [self] in lock.lock(); defer { lock.unlock() }; return _installed ? bundle : nil },
                      installedVersion: { [self] in lock.lock(); defer { lock.unlock() }; return _version },
                      applicationRunning: { [self] in lock.lock(); defer { lock.unlock() }; return _running },
                      processFacts: { [self] pid in
                          lock.lock(); defer { lock.unlock() }
                          guard _alive, pid == _pid else { return nil }
                          return .init(startSeconds: _start.0, startMicroseconds: _start.1, path: _path ?? enginePath, isZombie: _zombie)
                      },
                      loopbackListeners: listeners ?? { [self] _ in
                          lock.lock(); defer { lock.unlock() }
                          return _listeners
                      },
                      readSettings: { [self] in lock.lock(); defer { lock.unlock() }; return _settingsData })
    }
}
