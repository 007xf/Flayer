import Foundation
import Network
import os
import Testing
@testable import Flayer

@MainActor
@Suite("MPV remote playback options", .serialized, .timeLimit(.minutes(2)))
struct MPVRemotePlaybackOptionsTests {
    nonisolated private static let mib = 1_048_576.0

    nonisolated private static var hasLibMPV: Bool {
        MPVBackend.defaultLibraryCandidates.contains { FileManager.default.fileExists(atPath: $0) }
    }

    nonisolated private static var hasFFmpeg: Bool {
        FixtureFFmpeg.shouldRun()
    }

    nonisolated private static func makeSilentWAV(seconds: Int, sampleRate: Int = 16_000) -> Data {
        let pcm = [UInt8](repeating: 0, count: seconds * sampleRate * 2)
        return Data(SurroundFixtures.wav(channels: 1, rate: sampleRate, data: pcm))
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flayer-\(prefix)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func makeCoordinator(in dir: URL, persistHistory: Bool = true, cache: RemoteMediaCache? = nil) -> PlaybackCoordinator {
        let defaults = TemporaryDefaults.make()
        var config = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                      persistHistory: persistHistory, playbackRangeStorageURL: nil)
        config.similarFiles = .selected
        let coordinator = PlaybackCoordinator(
            configuration: config,
            playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json"), defaults: defaults),
            library: MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")),
            commandDefaults: defaults,
            installsCommandRuntime: false
        )
        coordinator.remoteCache = cache
        return coordinator
    }

    /// A film played through the byte cache delivers one natural finish, even if its header overstates its duration.
    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV), arguments: [false, true])
    func aFilmThroughTheByteCacheEndsOnce(shorterThanHeader: Bool) async throws {
        let dir = try makeTempDir("stall-normal-end")
        defer { try? FileManager.default.removeItem(at: dir) }
        let nominal = Self.makeSilentWAV(seconds: shorterThanHeader ? 30 : 2, sampleRate: 48_000)
        let wav = shorterThanHeader ? Data(nominal.prefix(44 + 13 * 48_000 * 2)) : nominal
        let server = try LoopbackHTTPServer { _ in
            .init(status: 200, headers: ["Content-Type": "audio/wav", "ETag": "\"normal-eof\""], body: wav)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let url = origin.appendingPathComponent("fixture.wav")
        let cache = RemoteMediaCache(root: dir.appendingPathComponent("bytes"), capacity: 16 << 20,
                                     blockSize: 64 << 10, minimumFreeSpace: 0, freeSpace: { _ in 1 << 30 })
        let c = makeCoordinator(in: dir, persistHistory: false, cache: cache)
        defer { c.library.close() }
        let stable = URL(string: "https://drive.example.invalid/fixture.wav")!
        c.drives = CacheDrive(stable: stable, target: url, version: .init(size: Int64(wav.count), etag: "\"normal-eof\""), includesAuthorization: false)
        var finishes = 0
        c.onPlaybackFinished = { _ in finishes += 1; return true }
        do {
            try await c.open(.init(source: .url(stable), autoplay: false, enginePreference: .mpv))
            _ = try #require(c.remoteCacheRoute)
            c.setRate(8); c.play()
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline && c.model.phase != .ended {
                if case .failed = c.model.phase { break }
                await Task.yield()
            }
            for _ in 0..<64 { await Task.yield() }
            print("normal EOF: short-header=\(shorterThanHeader), phase=\(c.model.phase), position=\(c.model.position), duration=\(String(describing: c.model.duration)), finishes=\(finishes)")
            #expect(c.model.phase == .ended && finishes == 1)
            await c.shutdown()
        } catch { await c.shutdown(); throw error }
    }

    // MARK: Local baseline pins

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV))
    func localFileOptionsAndSeekCommandsArePinned() async throws {
        let dir = try makeTempDir("local-pin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("01 local.wav")
        try Self.makeSilentWAV(seconds: 30).write(to: wav)
        let logFile = dir.appendingPathComponent("mpv-local.log")

        let coordinator = makeCoordinator(in: dir, persistHistory: false)
        defer { coordinator.library.close() }
        do {
            try await coordinator.open(.init(source: .url(wav), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            #expect(try await core.propertyDouble("options/network-timeout") == 15)
            #expect(try await core.propertyString("options/cache") == "auto")
            #expect(try await core.propertyDouble("options/cache-secs") == 3_600_000)
            #expect(try await core.propertyDouble("options/demuxer-max-bytes") == 150 * Self.mib)
            #expect(try await core.propertyDouble("options/demuxer-max-back-bytes") == 50 * Self.mib)
            #expect(try await core.propertyFlag("options/cache-on-disk") == false)

            try await core.setProperty("log-file", string: logFile.path)
            try await core.seek(to: 5)
            _ = coordinator.seekRelative(5)
            let seekDeadline = Date().addingTimeInterval(3)
            while Date() < seekDeadline {
                let text = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
                let seekLines = text.split(separator: "\n").filter { $0.contains("Run command: seek") }
                if seekLines.count >= 2 { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try await core.setProperty("log-file", string: "")
            let seekLines = try String(contentsOf: logFile, encoding: .utf8)
                .split(separator: "\n")
                .map(String.init)
                .filter { $0.contains("Run command: seek") }
            #expect(seekLines.count >= 2)
            #expect(seekLines.allSatisfy { $0.contains("absolute+exact") },
                    "Local file seeks must stay absolute+exact, saw: \(seekLines)")
            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    // MARK: M8: Extended network-timeout (60 s) and ready wait (150 s) policy

    @Test func extendedNetworkTimeoutAndReadyWaitPolicyMatchesSourceKinds() throws {
        let local = URL(fileURLWithPath: "/Volumes/Media/Example.mkv")
        let directHTTP = try #require(URL(string: "http://media.example.invalid/clip.mkv"))
        let directHTTPS = try #require(URL(string: "https://media.example.invalid/clip.mp4"))
        let cachedLoopback = try #require(URL(string: "http://127.0.0.1:45123/r/token"))
        let hlsVOD = try #require(URL(string: "https://media.example.invalid/playlist.m3u8"))
        let ftpFile = try #require(URL(string: "ftp://media.example.invalid/clip.mkv"))
        let davScheme = try #require(URL(string: "davs://media.example.invalid/clip.mkv"))

        #expect(MPVNetworkCachePolicy.defaultNetworkTimeout == 15)
        #expect(MPVNetworkCachePolicy.remoteFileNetworkTimeout == 60)
        #expect(MPVNetworkCachePolicy.remoteFileReadyTimeout == 150)

        // Local file: 15 s global, 20 s ready wait.
        let localSource = MPVNetworkCachePolicy.Source.classify(local, isLive: false, isKnownFile: true)
        #expect(!MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: local, source: localSource))
        #expect(MPVNetworkCachePolicy.readyTimeout(isLocalFile: true, usesExtendedNetworkTimeout: false) == 20)

        // Live stream: 15 s global, 35 s ready wait.
        let liveSource = MPVNetworkCachePolicy.Source.classify(directHTTPS, isLive: true, isOnDemand: true)
        #expect(!MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: directHTTPS, source: liveSource))
        #expect(MPVNetworkCachePolicy.readyTimeout(isLocalFile: false, usesExtendedNetworkTimeout: false) == 35)

        // HLS VOD: 15 s global, 35 s ready wait.
        let vodSource = MPVNetworkCachePolicy.Source.classify(hlsVOD, isLive: false, isOnDemand: true)
        #expect(vodSource == .onDemandStream)
        #expect(!MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: hlsVOD, source: vodSource))

        // Non-http(s) protocols: 15 s global, 35 s ready wait.
        #expect(!MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: ftpFile, source: .remoteFile))
        #expect(!MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: davScheme, source: .remoteFile))

        // http(s) remote and cached/drive files: 60 s per-file, 150 s ready wait.
        #expect(MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: directHTTP, source: .remoteFile))
        #expect(MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: directHTTPS, source: .remoteFile))
        #expect(MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: cachedLoopback, source: .remoteFile))
        #expect(MPVNetworkCachePolicy.usesExtendedNetworkTimeout(url: cachedLoopback, source: .cachedRemoteFile))
        #expect(MPVNetworkCachePolicy.readyTimeout(isLocalFile: false, usesExtendedNetworkTimeout: true) == 150)
    }

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV))
    func perFileNetworkTimeoutIs60ForHTTPAndCachedRemoteFilesAndRestores15ForLocalAndLive() async throws {
        let dir = try makeTempDir("timeout-60")
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = Self.makeSilentWAV(seconds: 4)
        let localFile = dir.appendingPathComponent("01 local.wav")
        try wav.write(to: localFile)

        let server = try LoopbackHTTPServer { _ in
            .init(status: 200, headers: [
                "Content-Type": "audio/wav",
                "ETag": "\"timeout-v1\""
            ], body: wav)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let remoteURL = origin.appendingPathComponent("files/clip.wav")

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 8 * 1024 * 1024, blockSize: 16 * 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, persistHistory: true, cache: cache)
        defer { coordinator.library.close() }
        do {
            // 1. Direct remote http file (cache off): network-timeout = 60.
            coordinator.remoteCache = nil
            try await coordinator.open(.init(source: .url(remoteURL), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            #expect(coordinator.remoteCacheRoute == nil)
            #expect(try await core.propertyDouble("options/network-timeout") == 60)

            // 2. Cached remote http file: network-timeout = 60.
            coordinator.remoteCache = cache
            try await coordinator.open(.init(source: .url(remoteURL), autoplay: false, enginePreference: .mpv))
            #expect(coordinator.remoteCacheRoute != nil)
            #expect(try await core.propertyDouble("options/network-timeout") == 60)

            // 3. Local file opened next on the same mpv core: restored to global 15 s.
            try await coordinator.open(.init(source: .url(localFile), autoplay: false, enginePreference: .mpv))
            #expect(try await core.propertyDouble("options/network-timeout") == 15)

            // 4. Live stream on the same mpv core: stays at global 15 s.
            _ = try await core.load(url: remoteURL, headers: [:], autoplay: false, networkCache: .unchanged, openingPlaybackIntent: nil)
            try await core.waitUntilReady(timeout: 15)
            #expect(try await core.propertyDouble("options/network-timeout") == 15)

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    // MARK: M8: mpv's reply to `seek` does not wait for network data

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV))
    func mpvSeekReplyDoesNotWaitForNetworkData() async throws {
        // 30-minute virtual PCM WAV (~57.6 MB, synthesized on the fly in O(1) memory).
        // Initial requests stream cleanly with TCP pacing; requests starting >= 20 MB stall silently.
        let stalledSeekArrived = AsyncStream<String>.makeStream()
        let server = try VirtualWAVMediaServer(durationSeconds: 1_800, stallFromOffset: 20_000_000) { range in
            stalledSeekArrived.continuation.yield(range)
        }
        defer {
            stalledSeekArrived.continuation.finish()
            server.stop()
        }
        let origin = try await server.start()
        let url = origin.appendingPathComponent("media/long.wav")

        let backend = try MPVBackend(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
        do {
            // Keep mpv's read-ahead tiny so it stays idle well below 20 MB after opening.
            try await backend.setProperty("cache", string: "no")
            try await backend.load(url: url, headers: [:], autoplay: false, networkCache: .unchanged, openingPlaybackIntent: nil)
            try await backend.waitUntilReady(timeout: 15)

            // Issue a seek to 1200 s (~38.4 MB, past stallFromOffset) while the server holds all headers and body.
            let seekStarted = ProcessInfo.processInfo.systemUptime
            try await backend.seek(to: 1_200)
            let seekElapsed = ProcessInfo.processInfo.systemUptime - seekStarted
            #expect(seekElapsed < 5.0, "mpv's reply to `seek` must return without waiting for network data (took \(seekElapsed)s)")

            // Confirm the seek genuinely triggered a ranged HTTP request that is still held silent on the server.
            var arrived = stalledSeekArrived.stream.makeAsyncIterator()
            let stalledRange = await arrived.next()
            #expect(stalledRange != nil, "Seeking to 1200 s must send a ranged request past 20 MB")
            #expect(server.stalledConnectionCount >= 1, "The seek request must still be held silent after seek() returned")

            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }

    // MARK: M8: Cancelling an open waiting on a silent server releases its cache route at once

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV))
    func cancellingOpenWaitingOnSilentServerReleasesCacheRouteAtOnce() async throws {
        let dir = try makeTempDir("silent-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let localWAV = dir.appendingPathComponent("01 fallback-local.wav")
        try Self.makeSilentWAV(seconds: 2).write(to: localWAV)

        let upstreamGetArrived = AsyncStream<String>.makeStream()
        let server = try VirtualWAVMediaServer(durationSeconds: 30, stallAll: true) { range in
            upstreamGetArrived.continuation.yield(range)
        }
        defer {
            upstreamGetArrived.continuation.finish()
            server.stop()
        }
        let origin = try await server.start()
        let silentURL = origin.appendingPathComponent("media/silent.wav")

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("RemoteBytes", isDirectory: true),
                                     capacity: 8 * 1024 * 1024, blockSize: 16 * 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, persistHistory: true, cache: cache)
        defer { coordinator.library.close() }
        var arrived = upstreamGetArrived.stream.makeAsyncIterator()

        func waitForRouteAndUpstreamGet() async throws -> URL {
            // Wait until the byte cache actually opened an upstream GET against the silent server.
            _ = await arrived.next()
            #expect(await cache.registrationCount() == 1)
            let routesBefore = RemoteCacheHTTPServer.shared.routeCount
            #expect(routesBefore >= 1)
            return silentURL
        }

        do {
            // 1. Cancel via stop() while mpv is waiting on the silent server.
            let open1 = Task { try await coordinator.open(.init(source: .url(silentURL), autoplay: false, enginePreference: .mpv)) }
            _ = try await waitForRouteAndUpstreamGet()
            coordinator.stop()
            do {
                try await open1.value
                Issue.record("Stopped open must throw cancellation")
            } catch let error as FlayerError {
                #expect(error.category == .cancelled)
            } catch is CancellationError {}
            await coordinator.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0, "stop() must release the waiting cache route at once")
            #expect(coordinator.remoteCacheRoute == nil)
            #expect(!coordinator.remoteCacheStatus.isActive)

            // 2. Cancel via close() while mpv is waiting on the silent server.
            let open2 = Task { try await coordinator.open(.init(source: .url(silentURL), autoplay: false, enginePreference: .mpv)) }
            _ = try await waitForRouteAndUpstreamGet()
            coordinator.close()
            do {
                try await open2.value
                Issue.record("Closed open must throw cancellation")
            } catch let error as FlayerError {
                #expect(error.category == .cancelled)
            } catch is CancellationError {}
            await coordinator.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0, "close() must release the waiting cache route at once")
            #expect(coordinator.remoteCacheRoute == nil)

            // 3. Supersede by opening another file while mpv is waiting on the silent server.
            let open3 = Task { try await coordinator.open(.init(source: .url(silentURL), autoplay: false, enginePreference: .mpv)) }
            _ = try await waitForRouteAndUpstreamGet()
            try await coordinator.open(.init(source: .url(localWAV), autoplay: false, enginePreference: .mpv))
            _ = try? await open3.value
            await coordinator.waitForRemoteCacheReleases()
            #expect(await cache.registrationCount() == 0, "Opening another file must release the superseded cache route at once")
            #expect(coordinator.remoteCacheRoute == nil)
            #expect(coordinator.model.media?.sourceURL == localWAV)

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    // MARK: M9: Keyframe seeks on HTTP(S) remote files only, exact seeks everywhere else

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV && MPVRemotePlaybackOptionsTests.hasFFmpeg),
          .timeLimit(.minutes(1)))
    func seekCommandStringsPerCallSiteMatchRemoteAndLocalRules() async throws {
        let dir = try makeTempDir("seek-precision")
        defer { try? FileManager.default.removeItem(at: dir) }
        let metaFile = dir.appendingPathComponent("chapters.ffmeta")
        try """
        ;FFMETADATA1
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=15000
        title=Intro
        [CHAPTER]
        TIMEBASE=1/1000
        START=15000
        END=30000
        title=Part 2
        """.write(to: metaFile, atomically: true, encoding: .utf8)
        let localFile = dir.appendingPathComponent("01 local.mkv")
        let p = try FixtureFFmpeg.makeProcess()
        p.arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", "color=black:s=160x90:r=24:d=30",
            "-i", metaFile.path, "-map_metadata", "1",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "24",
            localFile.path
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)

        let bytes = try Data(contentsOf: localFile)
        let server = try LoopbackHTTPServer { _ in
            .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"seek-v1\""], body: bytes)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let remoteURL = origin.appendingPathComponent("media/remote.mkv")

        let coordinator = makeCoordinator(in: dir, persistHistory: true, cache: nil)
        defer { coordinator.library.close() }
        let session = FlayerSession(controller: coordinator)
        let catalog = try CommandCatalog()
        let commandRuntime = CommandCatalogRuntime(controller: coordinator, catalog: catalog)
        commandRuntime.inputHandler = { request in
            request.purpose == .seekTime ? .number(14.0) : nil
        }

        func verify(url: URL, isRemote: Bool) async throws {
            try await coordinator.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            try #require(coordinator.model.chapters.count >= 2)
            let recorded = AsyncStream<[String]>.makeStream()
            await core.setCommandObserver { args in
                recorded.continuation.yield(args)
            }
            var iterator = recorded.stream.makeAsyncIterator()
            func nextCommand(named expectedName: String? = nil) async throws -> [String] {
                while let args = await iterator.next() {
                    if expectedName == nil || args.first == expectedName { return args }
                }
                throw CancellationError()
            }

            func waitUntil(timeout: Duration = .seconds(5), _ description: String,
                           condition: @MainActor () async -> Bool) async throws {
                let deadline = ContinuousClock.now + timeout
                while !(await condition()) {
                    try #require(ContinuousClock.now < deadline, "Timed out waiting for \(description)")
                    await withTaskGroup(of: Void.self) { group in
                        group.addTask { @MainActor in
                            await FlayerObservation.nextChange {
                                _ = coordinator.model.phase
                                _ = coordinator.model.position
                            }
                        }
                        group.addTask {
                            try? await Task.sleep(for: .milliseconds(200))
                        }
                        _ = await group.next()
                        group.cancelAll()
                    }
                }
            }

            // 1. Seek-bar commit call site (ScrubberView.commitSeek -> precision: .keyframe)
            ScrubberView.commitSeek(fraction: 10.0 / 30.0, duration: 30.0, on: session)
            #expect(try await nextCommand(named: "seek") == ["seek", "10.0", isRemote ? "absolute+keyframes" : "absolute+exact"])

            // On local files (exact seeks), wait for model.position to settle near 10.0 so relative step target assertions are deterministic.
            if !isRemote {
                try await waitUntil("local position near 10.0 s") { abs(coordinator.model.position - 10.0) <= 1.0 }
            }

            // 2. +/- step commands (.relative targets)
            let posBeforeForward = coordinator.model.position
            coordinator.seek(.relative(5))
            let forwardStep = try await nextCommand(named: "seek")
            if isRemote {
                #expect(forwardStep == ["seek", "5.0", "relative+keyframes"])
            } else {
                #expect(forwardStep.count == 3 && forwardStep[0] == "seek" && forwardStep[2] == "absolute+exact")
                let target = try #require(Double(forwardStep[1]))
                #expect(abs(target - (posBeforeForward + 5.0)) < 1.0, "Local +5 step target mismatch: \(forwardStep) from \(posBeforeForward)")
            }

            if !isRemote {
                try await waitUntil("local position near 15.0 s") { abs(coordinator.model.position - 15.0) <= 1.5 }
            }
            let posBeforeBackward = coordinator.model.position
            _ = coordinator.seekRelative(-5)
            let backwardStep = try await nextCommand(named: "seek")
            if isRemote {
                #expect(backwardStep == ["seek", "-5.0", "relative+keyframes"])
            } else {
                #expect(backwardStep.count == 3 && backwardStep[0] == "seek" && backwardStep[2] == "absolute+exact")
                let target = try #require(Double(backwardStep[1]))
                #expect(abs(target - (posBeforeBackward - 5.0)) < 1.0, "Local -5 step target mismatch: \(backwardStep) from \(posBeforeBackward)")
            }

            // 3. Chapter click call site (InspectorView ChaptersTab.seekChapter)
            let chapter1 = coordinator.model.chapters[1]
            ChaptersTab.seekChapter(chapter1, on: session)
            #expect(try await nextCommand(named: "seek") == ["seek", "15.0", "absolute+exact"])

            // 4. Bookmark click call sites (ChaptersTab.seekBookmark & QuickSearchView.seekBookmark)
            let mark = FlayerBookmark(title: "Mark", time: 12.0)
            ChaptersTab.seekBookmark(mark, on: session)
            #expect(try await nextCommand(named: "seek") == ["seek", "12.0", "absolute+exact"])
            QuickSearchView.seekBookmark(mark, on: session)
            #expect(try await nextCommand(named: "seek") == ["seek", "12.0", "absolute+exact"])

            // 5. Subtitle cue click call site (SubtitleBrowserView.seekCue) & scene browser (SceneBrowserView.seekScene)
            let cue = SubtitleCue(id: 1, start: 8.0, end: 10.0, text: "Line")
            SubtitleBrowserView.seekCue(cue, on: session)
            #expect(try await nextCommand(named: "seek") == ["seek", "8.01", "absolute+exact"])
            SceneBrowserView.seekScene(at: 11.0, on: session)
            #expect(try await nextCommand(named: "seek") == ["seek", "11.0", "absolute+exact"])

            // 6. Time dialog call site (CommandCatalogRuntime .seekTime -> flayer.menu.101_0_9_6_23)
            #expect(commandRuntime.perform(FlayerCommandID(rawValue: "flayer.menu.101_0_9_6_23")))
            #expect(try await nextCommand(named: "seek") == ["seek", "14.0", "absolute+exact"])

            // 7. Percent seek
            coordinator.seek(.percent(0.5))
            let percentSeek = try await nextCommand(named: "seek")
            #expect(percentSeek.count == 3 && percentSeek[0] == "seek" && percentSeek[2] == "absolute+exact")
            let percentTarget = try #require(Double(percentSeek[1]))
            #expect(abs(percentTarget - 15.0) < 0.5, "50% seek on 30 s video should target ~15 s, saw \(percentSeek)")

            // 8. Frame step
            coordinator.seek(.frames(1))
            #expect(try await nextCommand(named: "frame-step") == ["frame-step"])
            coordinator.seek(.frames(-1))
            #expect(try await nextCommand(named: "frame-back-step") == ["frame-back-step"])

            // 9. Backward playback hold
            coordinator.seek(.absolute(20))
            #expect(try await nextCommand(named: "seek") == ["seek", "20.0", "absolute+exact"])
            try await waitUntil("position >= 18.0 s before backward hold") { coordinator.model.position >= 18.0 }
            var clockNow = 100.0
            coordinator.playbackClock = { clockNow }
            coordinator.play()
            try await waitUntil("playing state before backward hold") {
                guard coordinator.model.phase == .playing else { return false }
                return await core.playbackSnapshot().state == .playing
            }
            let posBeforeHold = coordinator.model.position
            try #require(coordinator.beginHoldPlayback(.backward) == .started(rate: FlayerScrubPlanner.rate))
            clockNow += 2
            let holdSeek = try await nextCommand(named: "seek")
            #expect(holdSeek.count == 3 && holdSeek[0] == "seek"
                    && holdSeek[2] == (isRemote ? "absolute+keyframes" : "absolute+exact"),
                    "Backward hold seek on \(isRemote ? "remote" : "local") saw \(holdSeek)")
            let holdTarget = try #require(Double(holdSeek[1]))
            #expect(holdTarget < posBeforeHold, "Backward hold target \(holdTarget) must be before \(posBeforeHold)")
            coordinator.endHoldPlayback()
            await coordinator.waitForHoldPlaybackToFinish()

            await core.setCommandObserver(nil)
            recorded.continuation.finish()
        }

        do {
            try await verify(url: localFile, isRemote: false)
            try await verify(url: remoteURL, isRemote: true)

            // 10. CLI seek path (FlayerPlaybackSession.seek(to:)) keeps absolute+exact on both local and remote files.
            let cliSession = try FlayerPlaybackSession(configuration: .init(audioEnabled: false, frameWidth: 160, frameHeight: 90))
            do {
                try await cliSession.open(localFile.path, autoplay: false)
                let cliLocalCommands = OSAllocatedUnfairLock(initialState: [[String]]())
                await cliSession.engine.setCommandObserver { args in cliLocalCommands.withLock { $0.append(args) } }
                try await cliSession.seek(to: 20.0)
                await cliSession.engine.setCommandObserver(nil)
                #expect(cliLocalCommands.withLock { $0 } == [["seek", "20.0", "absolute+exact"]])

                // Even when the underlying engine has remote-file options active, FlayerPlaybackSession.seek(to:) stays exact.
                _ = try await cliSession.engine.load(url: remoteURL, headers: [:], autoplay: false,
                                                     networkCache: .remoteFile, openingPlaybackIntent: nil)
                try await cliSession.engine.waitUntilReady()
                let cliRemoteCommands = OSAllocatedUnfairLock(initialState: [[String]]())
                await cliSession.engine.setCommandObserver { args in cliRemoteCommands.withLock { $0.append(args) } }
                try await cliSession.seek(to: 20.0)
                await cliSession.engine.setCommandObserver(nil)
                #expect(cliRemoteCommands.withLock { $0 } == [["seek", "20.0", "absolute+exact"]])
                await cliSession.close()
            } catch {
                await cliSession.close()
                throw error
            }

            // 11. Resume seek paths on open (explicit startTime & saved library resume) keep exact seeks (never keyframes).
            let core = try #require(coordinator.mpv)
            let resumeCommands = OSAllocatedUnfairLock(initialState: [[String]]())
            await core.setCommandObserver { args in
                if args.first == "seek" { resumeCommands.withLock { $0.append(args) } }
            }
            try await coordinator.open(.init(source: .url(localFile), autoplay: false, startTime: 11.0, enginePreference: .mpv))
            await core.setCommandObserver(nil)
            #expect(resumeCommands.withLock { $0 } == [["seek", "11.0", "absolute+exact"]])

            coordinator.close()
            coordinator.library.saveResumePosition(source: MediaSource(url: localFile, kind: .file), seconds: 9.0, duration: 30.0)
            let savedResumeCommands = OSAllocatedUnfairLock(initialState: [[String]]())
            await core.setCommandObserver { args in
                if args.first == "seek" { savedResumeCommands.withLock { $0.append(args) } }
            }
            try await coordinator.open(.init(source: .url(localFile), autoplay: false, enginePreference: .mpv))
            await core.setCommandObserver(nil)
            #expect(savedResumeCommands.withLock { $0 } == [["seek", "9.0", "absolute+exact"]])

            // Remote explicit startTime & saved library resume pass exact start= in loadfile and never issue a keyframe seek.
            let remoteStartCommands = OSAllocatedUnfairLock(initialState: [[String]]())
            await core.setCommandObserver { args in
                if args.first == "loadfile" || args.first == "seek" { remoteStartCommands.withLock { $0.append(args) } }
            }
            try await coordinator.open(.init(source: .url(remoteURL), autoplay: false, startTime: 11.0, enginePreference: .mpv))
            await core.setCommandObserver(nil)
            let remoteStartLog = remoteStartCommands.withLock { $0 }
            #expect(remoteStartLog.contains { $0.first == "loadfile" && ($0.last?.contains("start=11.000") == true) })
            #expect(remoteStartLog.filter { $0.first == "seek" }.isEmpty)

            coordinator.close()
            coordinator.library.saveResumePosition(source: MediaSource(url: remoteURL, kind: .url), seconds: 9.0, duration: 30.0)
            let remoteResumeCommands = OSAllocatedUnfairLock(initialState: [[String]]())
            await core.setCommandObserver { args in
                if args.first == "loadfile" || args.first == "seek" { remoteResumeCommands.withLock { $0.append(args) } }
            }
            try await coordinator.open(.init(source: .url(remoteURL), autoplay: false, enginePreference: .mpv))
            await core.setCommandObserver(nil)
            let remoteResumeLog = remoteResumeCommands.withLock { $0 }
            #expect(remoteResumeLog.contains { $0.first == "loadfile" && ($0.last?.contains("start=9.000") == true) })
            #expect(remoteResumeLog.filter { $0.first == "seek" }.isEmpty)

            withExtendedLifetime(session) {}
            commandRuntime.shutdown()
            await coordinator.shutdown()
        } catch {
            commandRuntime.shutdown()
            await coordinator.shutdown()
            throw error
        }
    }

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV && MPVRemotePlaybackOptionsTests.hasFFmpeg))
    func forwardStepJustAfterKeyframeOnLongGOPRemoteVideoUsesRelativeKeyframesAndMovesForward() async throws {
        let dir = try makeTempDir("long-gop-step")
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("long-gop.mkv")
        let p = try FixtureFFmpeg.makeProcess()
        p.arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", "color=black:s=160x90:r=24:d=16",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-g", "120", "-keyint_min", "120", "-sc_threshold", "0",
            movie.path
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)

        let bytes = try Data(contentsOf: movie)
        let server = try LoopbackHTTPServer { _ in
            .init(status: 200, headers: ["Content-Type": "video/x-matroska", "ETag": "\"gop-v1\""], body: bytes)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let remoteURL = origin.appendingPathComponent("media/long-gop.mkv")

        let coordinator = makeCoordinator(in: dir, persistHistory: false, cache: nil)
        defer { coordinator.library.close() }
        do {
            try await coordinator.open(.init(source: .url(remoteURL), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            // Position at t = 1.0 s (just after keyframe 0 s, well before next keyframe at 5.0 s).
            try await core.seek(to: 1.0)
            let beforePosDeadline = Date().addingTimeInterval(3)
            while abs((await core.playbackSnapshot()).position - 1.0) > 0.25 && Date() < beforePosDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let posBefore = (await core.playbackSnapshot()).position
            try #require(posBefore >= 0.75 && posBefore <= 1.5, "Expected starting position near 1.0 s, got \(posBefore)")

            let recorded = AsyncStream<[String]>.makeStream()
            await core.setCommandObserver { args in
                if args.first == "seek" { recorded.continuation.yield(args) }
            }
            defer {
                recorded.continuation.finish()
                Task { await core.setCommandObserver(nil) }
            }
            var it = recorded.stream.makeAsyncIterator()

            // +2 s forward step: an `absolute+keyframes` seek to 3.0 s would snap backward to 0.0 s;
            // `relative+keyframes` sets SEEK_FORWARD in mpv and advances to the 5.0 s keyframe.
            coordinator.seek(.relative(2))
            let cmd = try #require(await it.next())
            #expect(cmd == ["seek", "2.0", "relative+keyframes"])

            let afterDeadline = Date().addingTimeInterval(3)
            while (await core.playbackSnapshot()).position <= posBefore + 0.5 && Date() < afterDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let posAfter = (await core.playbackSnapshot()).position
            #expect(posAfter > posBefore + 0.5,
                    "Forward +2 s relative+keyframes step from \(posBefore) s must advance forward, not snap back (landed at \(posAfter) s)")

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasFFmpeg))
    func avFoundationSeeksStayExactOnLongGOPRemoteHTTPFile() async throws {
        let dir = try makeTempDir("av-exact-f1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp4 = dir.appendingPathComponent("long-gop.mp4")
        let p = try FixtureFFmpeg.makeProcess()
        p.arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", "color=black:s=160x90:r=24:d=16",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-g", "120", "-keyint_min", "120", "-sc_threshold", "0",
            "-movflags", "+faststart",
            mp4.path
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)

        let bytes = try Data(contentsOf: mp4)
        let server = try LoopbackHTTPServer { _ in
            .init(status: 200, headers: ["Content-Type": "video/mp4", "ETag": "\"av-exact-v1\""], body: bytes)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let remoteURL = origin.appendingPathComponent("media/long-gop.mp4")

        // 1. Coordinator on AVFoundation: scrub commit (.keyframe) and .relative steps remain exact (0.02 s tolerance),
        //    landing at non-keyframe times 1.0 s, 3.0 s, and 7.5 s instead of snapping to keyframes at 0/5/10 s.
        let coordinator = makeCoordinator(in: dir, persistHistory: false, cache: nil)
        defer { coordinator.library.close() }
        do {
            try await coordinator.open(.init(source: .url(remoteURL), autoplay: false, enginePreference: .avfoundation))
            try #require(coordinator.model.engine == .avfoundation)

            func waitForAVTime(near target: Double) async throws -> Double {
                let deadline = Date().addingTimeInterval(5)
                while Date() < deadline {
                    let current = coordinator.avEngine.player.currentTime().seconds
                    if current.isFinite && abs(current - target) < 0.25 { return current }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                return coordinator.avEngine.player.currentTime().seconds
            }

            coordinator.seek(.absolute(1.0), precision: .keyframe)
            let t1 = try await waitForAVTime(near: 1.0)
            #expect(abs(t1 - 1.0) < 0.25, "AVFoundation scrub commit must stay exact (0.02 s tolerance), landed at \(t1)")

            coordinator.seek(.relative(2.0))
            let t3 = try await waitForAVTime(near: 3.0)
            #expect(abs(t3 - 3.0) < 0.25, "AVFoundation relative step must stay exact, landed at \(t3)")

            coordinator.seek(.absolute(7.5))
            let t75 = try await waitForAVTime(near: 7.5)
            #expect(abs(t75 - 7.5) < 0.25, "AVFoundation absolute seek must stay exact, landed at \(t75)")

            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }

        // 2. Direct PlaybackEngine and AppState signatures: exact pre-package 1-argument API and 0.02 s exact seeks.
        let _: @MainActor (AppState) -> (Double) -> Void = AppState.seek(to:)
        let _: @MainActor (AppState) -> (Double) -> Void = AppState.seek(by:)
        let _: @MainActor (PlaybackEngine) -> (Double) -> Void = PlaybackEngine.seek(to:)

        let engine = PlaybackEngine()
        defer { engine.unload() }
        engine.player.isMuted = true
        await engine.load(MediaSource(url: remoteURL, kind: .url), autoplay: false)
        let readyDeadline = Date().addingTimeInterval(5)
        while (engine.duration <= 0 || !engine.isSeekable) && Date() < readyDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(engine.duration > 10 && engine.isSeekable)

        func waitForEngineTime(near target: Double) async throws -> Double {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let current = engine.player.currentTime().seconds
                if current.isFinite && abs(current - target) < 0.25 { return current }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            return engine.player.currentTime().seconds
        }

        engine.seek(to: 1.0)
        let c1 = try await waitForEngineTime(near: 1.0)
        #expect(abs(c1 - 1.0) < 0.25, "PlaybackEngine.seek(to:) must stay exact, landed at \(c1)")

        engine.seek(to: c1 + 2.0)
        let c3 = try await waitForEngineTime(near: 3.0)
        #expect(abs(c3 - 3.0) < 0.25, "PlaybackEngine step seek must stay exact, landed at \(c3)")
    }

    // MARK: M10: Read-ahead option sets by routing (cached+persistent, cached+non-persistent, direct, HLS VOD, local)

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV))
    func readAheadOptionsMatchRoutingAcrossCachedPersistentNonPersistentDirectHLSVODAndLocal() async throws {
        let dir = try makeTempDir("readahead-m10")
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = Self.makeSilentWAV(seconds: 4)
        let localFile = dir.appendingPathComponent("01 local.wav")
        try wav.write(to: localFile)

        let server = try LoopbackHTTPServer { request in
            if request.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>\(request.path)</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:resourcetype/>
                        <D:getcontentlength>\(wav.count)</D:getcontentlength>
                        <D:getetag>"opaque-v1"</D:getetag>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                """
                return .init(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(xml.utf8))
            }
            if request.path.hasSuffix("/opaque-stream") {
                return .init(status: 200, headers: [
                    "Content-Type": "application/octet-stream",
                    "ETag": "\"opaque-v1\""
                ], body: wav)
            }
            return .init(status: 200, headers: [
                "Content-Type": "audio/wav",
                "ETag": "\"clip-v1\""
            ], body: wav)
        }
        defer { server.stop() }
        let origin = try await server.start()
        let davBase = origin.appendingPathComponent("dav")
        let opaqueURL = davBase.appendingPathComponent("opaque-stream")
        let directURL = origin.appendingPathComponent("files/clip.wav")
        let manifestURL = origin.appendingPathComponent("vod/index.m3u8")

        let driveRegistry = RemoteDriveRegistry()
        driveRegistry.setProviders([
            WebDAVDriveProvider(id: "webdav:m10", displayName: "M10", baseURL: davBase, credentials: { nil })
        ], for: .webDAV)

        let directTiers: Set<[Double]> = [
            [192 * Self.mib, 64 * Self.mib],
            [384 * Self.mib, 128 * Self.mib],
            [768 * Self.mib, 256 * Self.mib]
        ]

        let writableCache = RemoteMediaCache(root: dir.appendingPathComponent("CacheWritable", isDirectory: true),
                                             capacity: 8 * 1024 * 1024, blockSize: 16 * 1024, minimumFreeSpace: 1024)
        let fullDiskCache = RemoteMediaCache(root: dir.appendingPathComponent("CacheFull", isDirectory: true),
                                             capacity: 8 * 1024 * 1024, blockSize: 16 * 1024, minimumFreeSpace: 1024,
                                             freeSpace: { _ in 512 })

        let persistentCoordinator = makeCoordinator(in: dir, persistHistory: true, cache: writableCache)
        persistentCoordinator.drives = driveRegistry
        let nonPersistentCoordinator = makeCoordinator(in: dir, persistHistory: false, cache: writableCache)
        nonPersistentCoordinator.drives = driveRegistry
        defer {
            persistentCoordinator.library.close()
            nonPersistentCoordinator.library.close()
        }

        do {
            // 1. Cached + persistent + writable, with an opaque extension-less loopback URL:
            //    cache-secs=60, 64 MiB forward, 32 MiB back, cache-on-disk=false, network-timeout=60.
            try await persistentCoordinator.open(.init(source: .url(opaqueURL), autoplay: false, enginePreference: .mpv))
            let core = try #require(persistentCoordinator.mpv)
            let opaqueRoute = try #require(persistentCoordinator.remoteCacheRoute)
            #expect(opaqueRoute.persistent)
            #expect(opaqueRoute.source.url.pathExtension.isEmpty)
            #expect(try await core.propertyString("options/cache") == "yes")
            #expect(try await core.propertyDouble("options/cache-secs") == 60)
            #expect(try await core.propertyDouble("options/demuxer-max-bytes") == 64 * Self.mib)
            #expect(try await core.propertyDouble("options/demuxer-max-back-bytes") == 32 * Self.mib)
            #expect(try await core.propertyFlag("options/cache-on-disk") == false)
            #expect(try await core.propertyDouble("options/network-timeout") == 60)

            // 2. Cached + persistent route whose store became non-writable (setPersistence(allowed: false)):
            //    falls back to direct read-ahead tier (cache-secs=120, normal byte tiers).
            await writableCache.setPersistence(allowed: false)
            try await persistentCoordinator.open(.init(source: .url(directURL), autoplay: false, enginePreference: .mpv))
            #expect(persistentCoordinator.remoteCacheRoute != nil)
            #expect(try await core.propertyString("options/cache") == "yes")
            #expect(try await core.propertyDouble("options/cache-secs") == 120)
            let nonWritableBytes = [
                try #require(try await core.propertyDouble("options/demuxer-max-bytes")),
                try #require(try await core.propertyDouble("options/demuxer-max-back-bytes"))
            ]
            #expect(directTiers.contains(nonWritableBytes), "Unexpected tier for non-writable store: \(nonWritableBytes)")
            #expect(try await core.propertyDouble("options/network-timeout") == 60)
            await writableCache.setPersistence(allowed: true)

            // 3. Cached + persistent route whose store has no free space (full disk):
            //    falls back to direct read-ahead tier (cache-secs=120, normal byte tiers).
            persistentCoordinator.remoteCache = fullDiskCache
            try await persistentCoordinator.open(.init(source: .url(directURL), autoplay: false, enginePreference: .mpv))
            #expect(persistentCoordinator.remoteCacheRoute != nil)
            #expect(try await core.propertyDouble("options/cache-secs") == 120)
            let fullDiskBytes = [
                try #require(try await core.propertyDouble("options/demuxer-max-bytes")),
                try #require(try await core.propertyDouble("options/demuxer-max-back-bytes"))
            ]
            #expect(directTiers.contains(fullDiskBytes), "Unexpected tier for full-disk store: \(fullDiskBytes)")

            // 4. Cached + non-persistent (history recording off):
            //    cache-secs=120 and normal byte tiers (not 64/32 MiB).
            try await nonPersistentCoordinator.open(.init(source: .url(directURL), autoplay: false, enginePreference: .mpv))
            let nonPersistCore = try #require(nonPersistentCoordinator.mpv)
            let nonPersistRoute = try #require(nonPersistentCoordinator.remoteCacheRoute)
            #expect(!nonPersistRoute.persistent)
            #expect(try await nonPersistCore.propertyString("options/cache") == "yes")
            #expect(try await nonPersistCore.propertyDouble("options/cache-secs") == 120)
            let nonPersistBytes = [
                try #require(try await nonPersistCore.propertyDouble("options/demuxer-max-bytes")),
                try #require(try await nonPersistCore.propertyDouble("options/demuxer-max-back-bytes"))
            ]
            #expect(directTiers.contains(nonPersistBytes), "Unexpected tier for non-persistent cache route: \(nonPersistBytes)")
            #expect(try await nonPersistCore.propertyDouble("options/network-timeout") == 60)

            // 5. Direct remote file (cache off):
            //    cache-secs=120, normal byte tiers, network-timeout=60.
            persistentCoordinator.remoteCache = nil
            try await persistentCoordinator.open(.init(source: .url(directURL), autoplay: false, enginePreference: .mpv))
            #expect(persistentCoordinator.remoteCacheRoute == nil)
            #expect(try await core.propertyString("options/cache") == "yes")
            #expect(try await core.propertyDouble("options/cache-secs") == 120)
            let directBytes = [
                try #require(try await core.propertyDouble("options/demuxer-max-bytes")),
                try #require(try await core.propertyDouble("options/demuxer-max-back-bytes"))
            ]
            #expect(directTiers.contains(directBytes), "Unexpected tier for direct remote file: \(directBytes)")
            #expect(try await core.propertyDouble("options/network-timeout") == 60)

            // 6. HLS VOD (.onDemandStream): unchanged byte tiers, default cache-secs (3600000), network-timeout=15.
            let vodSource = MPVNetworkCachePolicy.Source.classify(manifestURL, isLive: false, isOnDemand: true, routing: .direct)
            #expect(vodSource == .onDemandStream)
            _ = try await core.load(url: directURL, headers: [:], autoplay: false, networkCache: vodSource, openingPlaybackIntent: nil)
            try await core.waitUntilReady(timeout: 15)
            #expect(try await core.propertyString("options/cache") == "yes")
            #expect(try await core.propertyDouble("options/cache-secs") == 3_600_000)
            let vodBytes = [
                try #require(try await core.propertyDouble("options/demuxer-max-bytes")),
                try #require(try await core.propertyDouble("options/demuxer-max-back-bytes"))
            ]
            #expect(directTiers.contains(vodBytes), "Unexpected tier for HLS VOD: \(vodBytes)")
            #expect(try await core.propertyFlag("options/cache-on-disk") == false)
            #expect(try await core.propertyDouble("options/network-timeout") == 15)

            // 7. Local file: mpv defaults unchanged (cache=auto, cache-secs=3600000, 150/50 MiB, timeout=15).
            try await persistentCoordinator.open(.init(source: .url(localFile), autoplay: false, enginePreference: .mpv))
            #expect(try await core.propertyString("options/cache") == "auto")
            #expect(try await core.propertyDouble("options/cache-secs") == 3_600_000)
            #expect(try await core.propertyDouble("options/demuxer-max-bytes") == 150 * Self.mib)
            #expect(try await core.propertyDouble("options/demuxer-max-back-bytes") == 50 * Self.mib)
            #expect(try await core.propertyFlag("options/cache-on-disk") == false)
            #expect(try await core.propertyDouble("options/network-timeout") == 15)

            await persistentCoordinator.shutdown()
            await nonPersistentCoordinator.shutdown()
        } catch {
            await persistentCoordinator.shutdown()
            await nonPersistentCoordinator.shutdown()
            throw error
        }
    }

    // MARK: player:F2 & F9: Extension-less HLS VOD and live web streams through coordinator stay unchanged

    @Test(.enabled(if: MPVRemotePlaybackOptionsTests.hasLibMPV && MPVRemotePlaybackOptionsTests.hasFFmpeg))
    func extensionlessHLSVODAndLiveStreamsThroughCoordinatorKeepPrePackageOptionsAndExactSeeks() async throws {
        let dir = try makeTempDir("hls-vod-live-f2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let segmentFile = dir.appendingPathComponent("segment.ts")
        let p = try FixtureFFmpeg.makeProcess()
        p.arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", "color=black:s=160x90:r=24:d=6",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "24",
            "-f", "mpegts", segmentFile.path
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        let segmentBytes = try Data(contentsOf: segmentFile)

        let server = try LoopbackHTTPServer { request in
            switch request.path {
            case "/vod/stream":
                let m3u8 = """
                #EXTM3U
                #EXT-X-VERSION:3
                #EXT-X-TARGETDURATION:6
                #EXT-X-MEDIA-SEQUENCE:0
                #EXT-X-PLAYLIST-TYPE:VOD
                #EXTINF:6.0,
                /seg/part.ts
                #EXT-X-ENDLIST
                """
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(m3u8.utf8))
            case "/live/stream":
                let m3u8 = """
                #EXTM3U
                #EXT-X-VERSION:3
                #EXT-X-TARGETDURATION:6
                #EXT-X-MEDIA-SEQUENCE:0
                #EXTINF:6.0,
                /seg/part.ts
                """
                return .init(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(m3u8.utf8))
            case "/seg/part.ts":
                return .init(status: 200, headers: ["Content-Type": "video/mp2t"], body: segmentBytes)
            default:
                return .notFound
            }
        }
        defer { server.stop() }
        let origin = try await server.start()
        let vodStreamURL = origin.appendingPathComponent("vod/stream") // no .m3u8 extension!
        let liveStreamURL = origin.appendingPathComponent("live/stream") // no .m3u8 extension!
        try #require(vodStreamURL.pathExtension.isEmpty && liveStreamURL.pathExtension.isEmpty)

        let vodPage = try #require(URL(string: "https://video.example.invalid/watch/vod-1"))
        let livePage = try #require(URL(string: "https://video.example.invalid/live/room-1"))

        actor WebStreamFixtureAdapter: LiveSiteAdapter {
            nonisolated let platform = FlayerLivePlatformInfo(id: "hls-f2-fixture", displayName: "Fixture", brandColorHex: 0)
            let vodPage: URL
            let livePage: URL
            let vodURL: URL
            let liveURL: URL

            init(vodPage: URL, livePage: URL, vodURL: URL, liveURL: URL) {
                self.vodPage = vodPage; self.livePage = livePage; self.vodURL = vodURL; self.liveURL = liveURL
            }

            nonisolated func match(_ url: URL) -> FlayerLivePlatformMatch? {
                if url == vodPage { return .init(platform: platform, roomID: "vod-1", normalizedURL: url) }
                if url == livePage { return .init(platform: platform, roomID: "room-1", normalizedURL: url) }
                return nil
            }

            func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
                let id = match.roomID ?? "vod-1"
                let status: LiveRoomInfo.Status = id == "vod-1" ? .replay : .live
                return .init(platform: platform, roomID: id, pageURL: match.normalizedURL, title: id, status: status)
            }

            func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
                let target = room.roomID == "vod-1" ? vodURL : liveURL
                return [LiveStreamCandidate(id: "hls.720", variantID: "hls.720", label: "720p", url: target,
                                            codec: "h264", transport: .hls, lineID: "hls-line", height: 90, width: 160)]
            }
        }

        let cache = RemoteMediaCache(root: dir.appendingPathComponent("Cache", isDirectory: true),
                                     capacity: 8 * 1024 * 1024, blockSize: 16 * 1024, minimumFreeSpace: 1024)
        let coordinator = makeCoordinator(in: dir, persistHistory: true, cache: cache)
        defer { coordinator.library.close() }
        let adapter = WebStreamFixtureAdapter(vodPage: vodPage, livePage: livePage, vodURL: vodStreamURL, liveURL: liveStreamURL)
        coordinator.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                      session: .init(store: LiveSessionStore()),
                                                      capabilities: .init())
        let session = FlayerSession(controller: coordinator)

        let directTiers: Set<[Double]> = [
            [192 * Self.mib, 64 * Self.mib],
            [384 * Self.mib, 128 * Self.mib],
            [768 * Self.mib, 256 * Self.mib]
        ]

        do {
            // 1. Extension-less HLS VOD opened through PlaybackCoordinator:
            //    must classify .onDemandStream (NOT .remoteFile / .cachedRemoteFile), keeping pre-package options & exact seeks.
            try await coordinator.open(.init(source: .url(vodPage), autoplay: false, enginePreference: .mpv))
            let core = try #require(coordinator.mpv)
            #expect(coordinator.remoteCacheRoute == nil, "Extension-less HLS VOD must never enter byte cache")
            #expect(try await core.propertyDouble("options/network-timeout") == 15)
            #expect(try await core.propertyString("options/cache") == "yes")
            #expect(try await core.propertyDouble("options/cache-secs") == 3_600_000)
            let vodBytes = [
                try #require(try await core.propertyDouble("options/demuxer-max-bytes")),
                try #require(try await core.propertyDouble("options/demuxer-max-back-bytes"))
            ]
            #expect(directTiers.contains(vodBytes), "HLS VOD must keep normal memory tiers, saw \(vodBytes)")
            #expect(try await core.propertyFlag("options/cache-on-disk") == false)

            let recordedVOD = AsyncStream<[String]>.makeStream()
            await core.setCommandObserver { args in
                if args.first == "seek" { recordedVOD.continuation.yield(args) }
            }
            var vodIt = recordedVOD.stream.makeAsyncIterator()
            ScrubberView.commitSeek(fraction: 2.0 / 6.0, duration: 6.0, on: session)
            let scrubCmd = try #require(await vodIt.next())
            #expect(scrubCmd == ["seek", "2.0", "absolute+exact"],
                    "Extension-less HLS VOD scrub commit must stay absolute+exact, saw \(scrubCmd)")
            coordinator.seek(.relative(1.5))
            let stepCmd = try #require(await vodIt.next())
            #expect(stepCmd.count == 3 && stepCmd[0] == "seek" && stepCmd[2] == "absolute+exact",
                    "Extension-less HLS VOD relative step must stay absolute+exact, saw \(stepCmd)")
            await core.setCommandObserver(nil)
            recordedVOD.continuation.finish()

            // 2. Real live stream opened through PlaybackCoordinator:
            //    must classify .unchanged (global 15 s timeout, cache=auto, cache-secs=3600000, exact seeks).
            try await coordinator.open(.init(source: .url(livePage), autoplay: false, enginePreference: .mpv))
            #expect(coordinator.remoteCacheRoute == nil)
            #expect(try await core.propertyDouble("options/network-timeout") == 15)
            #expect(try await core.propertyString("options/cache") == "auto")
            #expect(try await core.propertyDouble("options/cache-secs") == 3_600_000)
            let liveCommands = OSAllocatedUnfairLock(initialState: [[String]]())
            await core.setCommandObserver { args in
                if args.first == "seek" { liveCommands.withLock { $0.append(args) } }
            }
            if (try? await core.propertyFlag("seekable")) == true {
                try await core.seek(to: 2.0, precision: .keyframe)
                _ = try await core.seekIfSeekable(by: 1.0, fallbackAbsolute: 3.0)
                await core.setCommandObserver(nil)
                let cmds = liveCommands.withLock { $0 }
                #expect(!cmds.isEmpty && cmds.allSatisfy { $0.last == "absolute+exact" })
            } else {
                #expect(try await core.seekIfSeekable(by: 1.0, fallbackAbsolute: 3.0) == false)
                await core.setCommandObserver(nil)
                #expect(liveCommands.withLock { $0 }.isEmpty)
            }

            withExtendedLifetime(session) {}
            await coordinator.shutdown()
        } catch {
            await coordinator.shutdown()
            throw error
        }
    }
}

/// Loopback HTTP/1.1 server serving a virtual silent PCM WAV in O(1) memory.
/// Answers HEAD immediately with exact length + strong ETag; serves ranged/full GETs in paced
/// chunks unless `stallAll` is set or the requested range starts at or past `stallFromOffset`,
/// in which case it records the request, fires `onStall`, and holds the socket completely silent.
private final class VirtualWAVMediaServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "flayer.tests.virtual-wav-server")
    private let lock = NSLock()
    private let header: Data
    private let totalLength: Int
    private let stallFromOffset: Int?
    private let stallAll: Bool
    private let onStall: (@Sendable (String) -> Void)?
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stalledConnections: [NWConnection] = []
    private var stopped = false

    init(durationSeconds: Int, sampleRate: Int = 16_000,
         stallFromOffset: Int? = nil, stallAll: Bool = false,
         onStall: (@Sendable (String) -> Void)? = nil) throws {
        let dataBytes = durationSeconds * sampleRate * 2
        var wav = Data()
        func put<T: FixedWidthInteger>(_ n: T) {
            var v = n.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8); put(UInt32(36 + dataBytes))
        wav.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(sampleRate)); put(UInt32(sampleRate * 2)); put(UInt16(2)); put(UInt16(16))
        wav.append(contentsOf: "data".utf8); put(UInt32(dataBytes))
        self.header = wav
        self.totalLength = wav.count + dataBytes
        self.stallFromOffset = stallFromOffset
        self.stallAll = stallAll
        self.onStall = onStall
    }

    deinit { stop() }

    var stalledConnectionCount: Int { lock.withLock { stalledConnections.count } }

    func start() async throws -> URL {
        let (created, port) = try await RemoteCacheWiringTests.startNonEphemeralListener(on: queue) { [weak self] connection in
            self?.accept(connection)
        }
        let abort = lock.withLock { () -> Bool in
            if stopped { return true }
            listener = created
            return false
        }
        if abort { created.cancel(); throw CancellationError() }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() {
        let (active, open) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let active = listener; listener = nil
            let open = Array(connections.values) + stalledConnections
            connections.removeAll(); stalledConnections.removeAll()
            return (active, open)
        }
        active?.cancel()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections[ObjectIdentifier(connection)] = connection }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.lock.withLock { _ = self.connections.removeValue(forKey: ObjectIdentifier(connection)) }
            default: break
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = buffer
            if let chunk { data.append(chunk) }
            if let (request, _) = LoopbackHTTPServer.parseWithRemainder(data) {
                self.handle(request, on: connection)
            } else if error != nil || complete || data.count > 1024 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: data)
            }
        }
    }

    private func handle(_ request: LoopbackHTTPServer.Request, on connection: NWConnection) {
        if request.method == "HEAD" {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(totalLength)\r\nAccept-Ranges: bytes\r\nETag: \"virtual-wav-v1\"\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let rangeHeader = request.header("range")
        let slice = rangeHeader.flatMap { LoopbackHTTPServer.byteRange($0, length: totalLength) } ?? (0..<totalLength)
        if stallAll || (stallFromOffset.map { slice.lowerBound >= $0 } ?? false) {
            lock.withLock { stalledConnections.append(connection) }
            onStall?(rangeHeader ?? "none")
            return
        }
        let status = rangeHeader != nil ? "206 Partial Content" : "200 OK"
        var head = "HTTP/1.1 \(status)\r\nContent-Type: audio/wav\r\nContent-Length: \(slice.count)\r\nAccept-Ranges: bytes\r\nETag: \"virtual-wav-v1\"\r\nConnection: close\r\n"
        if rangeHeader != nil {
            head += "Content-Range: bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(totalLength)\r\n"
        }
        head += "\r\n"
        connection.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.streamSlice(slice, cursor: slice.lowerBound, on: connection)
        })
    }

    private func streamSlice(_ slice: Range<Int>, cursor: Int, on connection: NWConnection) {
        let isStopped = lock.withLock { stopped }
        guard !isStopped, cursor < slice.upperBound else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let chunkSize = min(64 * 1024, slice.upperBound - cursor)
        var chunk = Data(count: chunkSize)
        if cursor < header.count {
            let overlap = min(header.count - cursor, chunkSize)
            chunk.replaceSubrange(0..<overlap, with: header[cursor..<(cursor + overlap)])
        }
        let nextCursor = cursor + chunkSize
        let isFinal = nextCursor >= slice.upperBound
        connection.send(content: chunk, contentContext: isFinal ? .finalMessage : .defaultMessage, isComplete: isFinal, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, !isFinal else {
                connection.cancel()
                return
            }
            self.streamSlice(slice, cursor: nextCursor, on: connection)
        })
    }
}
