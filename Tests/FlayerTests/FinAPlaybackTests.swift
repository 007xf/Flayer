import Foundation
import Testing
@testable import Flayer

@MainActor @Suite("Playback boundaries", .serialized, .timeLimit(.minutes(2)), OfflineDiskIsolation())
struct FinAPlaybackTests {
    typealias Fixture = OfflinePlaybackCoordinatorTests.StoredSeries

    private func withPlayer(_ body: @MainActor (Fixture) async throws -> Void) async throws {
        try await FlayerUITestEnvironment.$renderDefaults.withValue(FlayerInMemoryDefaults()) {
            try await OfflinePlaybackCoordinatorTests().withStoredSeries(defaultLayout: true, body)
        }
    }

    @MainActor private final class Gate {
        var reached = false
        private var waiter: CheckedContinuation<Void, Never>?
        func hold() async {
            reached = true
            await withCheckedContinuation { waiter = $0 }
        }
        func resume() { waiter?.resume(); waiter = nil }
    }

    private func until(_ predicate: @MainActor () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(6))
        while !predicate(), ContinuousClock.now < end { try Task.checkCancellation(); await Task.yield() }
        try #require(predicate())
    }

    @Test(arguments: ["close", "seek", "open", "recover", "invalid", "occupied", "user", "commandCancel", "quit", "active"])
    func finishingPackets(_ action: String) async throws {
        try await withPlayer { f in
            let c = f.session.controller, fm = FileManager.default
            let folder = c.library.databaseURL.deletingLastPathComponent()
            let file = folder.appendingPathComponent("时轨之门.mkv") // l10n-ignore
            let other = folder.appendingPathComponent("晴空物语.mkv") // l10n-ignore
            let destination = folder.appendingPathComponent("星环战记.mkv") // l10n-ignore
            let ff = try #require(BackendToolLocator.executable("ffmpeg"))
            let made = try await BackendProcess.run(executable: ff, arguments: [
                "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x80:rate=10:duration=10",
                "-an", "-c:v", "libx264", "-bf", "0", "-g", "10", "-preset", "ultrafast", file.path
            ])
            try #require(made.status == 0)
            try fm.copyItem(at: file, to: other)
            var url = file
            if action == "recover" {
                let host = "room.fixture.invalid"
                url = try #require(URL(string: "https://\(host)/watch/1"))
                let adapter = QualityFixtureAdapter(host: host, status: .live) {
                    [LiveStreamCandidate(id: "local", variantID: "a", label: "时轨之门", // l10n-ignore
                                         url: file, transport: .http, lineID: "a")]
                }
                c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]),
                                                    session: c.liveHTTPSession, capabilities: .init())
            }
            try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
            let capture = c.captureService, runtime = try #require(c.commandRuntime)
            try await capture.startRecording(.init(destination: destination, format: .nativePackets))
            if action == "active" {
                try await c.open(.init(source: .url(other), autoplay: false, enginePreference: .mpv))
                #expect(capture.state == .cancelled)
                #expect(!fm.fileExists(atPath: destination.path))
                return
            }
            let gate = Gate()
            var staged: URL?
            capture.didClosePacketStream = { staged = $0; await gate.hold() }
            defer { gate.resume(); capture.didClosePacketStream = nil }
            c.perform(.init(rawValue: "flayer.capture.stop"))
            try await until { gate.reached }
            let staging = try #require(staged)
            try #require(capture.state == .exporting)
            // At pause the packet input may have been exhausted before recording began.
            // Seed known bytes only after the real mpv stream has closed; run actual verification and publication.
            let bytes = action == "invalid" ? Data("broken".utf8) : try Data(contentsOf: file)
            try bytes.write(to: staging, options: .atomic)
            let sentinel = Data("occupied".utf8)
            if action == "occupied" { try sentinel.write(to: destination) }
            var done = false
            let interruption = Task { @MainActor in
                defer { done = true }
                switch action {
                case "close": c.close()
                case "seek": c.seek(.absolute(2))
                case "open": try await c.open(.init(source: .url(other), autoplay: false, enginePreference: .mpv))
                case "recover": try await c.recoverLive(token: c.generation, refreshOnly: false)
                case "user": await capture.cancelRecording()
                case "commandCancel":
                    let record = try #require(runtime.catalog.records.first { $0.action?.name == "recordCancel" })
                    let command = FlayerCommandID(rawValue: record.id)
                    let stop = FlayerCommandID(rawValue: "flayer.capture.stop")
                    #expect(runtime.state(of: stop)?.isEnabled == false)
                    try #require(runtime.state(of: command)?.isEnabled == true)
                    c.perform(command)
                    try await until { capture.state == .cancelled }
                case "quit": await c.shutdown()
                default: break
                }
            }
            defer { interruption.cancel() }
            try await until { done || capture.state == .cancelled || (action == "quit" && c.originalSource == nil) }
            gate.resume()
            try await interruption.value
            try await until { !capture.hasActiveJobs && !runtime.hasPendingCommands }
            let savedBytes = try? Data(contentsOf: destination)
            let keptBytes = try? Data(contentsOf: staging)
            switch action {
            case "invalid", "occupied":
                let name = staging.deletingLastPathComponent().lastPathComponent + "/" + staging.lastPathComponent
                #expect(runtime.lastError?.message.contains(name) == true)
                #expect(keptBytes == bytes)
                #expect(savedBytes == (action == "occupied" ? sentinel : nil))
            case "user", "commandCancel":
                #expect(capture.state == .cancelled)
                #expect(savedBytes == nil && keptBytes == nil)
            case "quit":
                #expect(savedBytes == bytes || keptBytes == bytes)
            default:
                #expect(capture.state == .saved(destination))
                #expect(savedBytes == bytes)
                #expect(keptBytes == nil)
            }
        }
    }

    @Test(arguments: ["engine", "advanced", "route"])
    func reopenUsesSourceClock(_ path: String) async throws {
        try await withPlayer { f in
            let c = f.session.controller
            let file = c.library.databaseURL.deletingLastPathComponent().appendingPathComponent("时轨之门.wav") // l10n-ignore
            try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: [UInt8](repeating: 0, count: 32_000))).write(to: file)
            c.scriptedEngineOpen = { engine, _ in
                c.model.media = .init(title: "时轨之门", sourceURL: file, engine: engine, renderer: "fixture") // l10n-ignore
                c.model.phase = .paused
            }
            defer { c.scriptedEngineOpen = nil }
            let input: FlayerEngineKind = path == "route" ? .avfoundation : .mpv
            try await c.open(.init(source: .url(file), autoplay: false, enginePreference: input))
            let rules = try VodHLSRules(authorizedOrigin: URL(string: "https://fixture.invalid")!, exactAdSegmentPaths: ["/gap.ts"])
            let rendition = VodHLSRendition(disposition: .edited, parts: [
                .init(playlist: Data(), duration: 300, sourceStart: 0, firstSequence: 0),
                .init(playlist: Data(), duration: 600, sourceStart: 330, firstSequence: 2)
            ], skippedSegments: 1, sourceDuration: 930)
            c.vodHLSLease = VodHLSPlaybackLease(url: file, rendition: rendition, rule: rules,
                                               routes: [], folder: nil, server: .shared)
            c.model.position = 600
            try #require(f.session.vodSourceSeconds(atPlayerTime: 600) == 630)
            switch path {
            case "route":
                // No registration, socket or receiver. Give the production route observer an inert item.
                let cache = RemoteMediaCache(root: file.deletingLastPathComponent().appendingPathComponent("cache"),
                    enabled: false, transport: .init(send: { _ in
                        Issue.record("Unexpected cache request"); throw CancellationError()
                    }))
                let identity = RemoteCacheIdentity.drive(id: "fixture", path: file.lastPathComponent, totalLength: 32_000,
                                                        validator: .declared("v1"))
                let direct = MediaSource(url: file)
                c.remoteCacheRoute = .init(cache: cache, generation: c.generation, source: direct, direct: direct,
                    main: .init(identity: identity, upstream: .init(url: file)), audio: nil, localURLs: [])
                let task = try #require(c.applyAVFoundationRoute(videoCodec: nil, externalPlaybackActive: true, isPlaying: false))
                await task.value
                #expect(c.remoteCacheRoute == nil)
            case "advanced": try await c.advancedMedia.selectEnginePreference(.avfoundation)
            default: try await c.switchEngine(.avfoundation)
            }
            #expect(c.lastOpenRequest?.startTime == 630)
            c.model.position = 601
            try await c.switchEngine(.mpv)
            #expect(c.lastOpenRequest?.startTime == 601)
        }
    }

    private struct LocalDrive: RemoteDriveResolving {
        let file: URL
        func owns(_ url: URL) -> Bool { url.host == "episodes.invalid" }
        func driveID(of url: URL) -> String? { owns(url) ? "fixture" : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { MediaSource(url: file) }
    }

    @Test(arguments: ["cancel", "close", "supersede", "cancelledError", "failure", "success"])
    func titleCopyOnlyFallsBackForCurrentFailure(_ action: String) async throws {
        try await withPlayer { f in
            let page = try OfflinePlaybackCoordinatorTests().grantSeries(f)
            let c = f.session.controller, offline = f.session.offline
            let source = try offline.grant(for: f.rows[0].url).source
            let ids = try f.rows.map { try OfflineEpisodeService.identity($0, source: source) }
            try await offline.setPolicy(.init(nextCount: 2), for: page, playing: f.rows[0].url)
            let saved = try await f.service.retainNext(in: page, playing: f.rows[0].url, source: source, selectedLocalCaptions: [:])
            try #require(saved == [.ready(ids[1]), .ready(ids[2])])
            let output = DriveTitleDetailSource.Output(local: page, driveName: "NAS", folderTitle: page.displayTitle,
                sizes: [:], entries: [:], sidecars: [], query: nil, season: 1, posterSeed: "1", posterTitle: page.displayTitle)
            var remote: [URL] = [], opened: [URL] = []
            let drive = DriveDetailBinding(output: output, historyOn: { true }, playQueue: { file, _, _ in remote.append(file.url) })
            let model = TitleDetailModel(drive: drive)
            let gate = Gate()
            c.scriptedEngineOpen = { _, media in
                opened.append(media.url)
                switch action {
                case "failure": throw FlayerError(category: .decoderFailure, message: "fixture")
                case "cancelledError": throw CancellationError()
                case "supersede": await gate.hold()
                default: break
                }
            }
            defer { gate.resume(); c.scriptedEngineOpen = nil }
            let task = try #require(TitleDetailOfflinePlay.play(page.files[1].continueRequest, model: model, session: f.session))
            if action == "cancel" { f.session.cancelOpen() }
            if action == "close" { c.close() }
            if action == "supersede" {
                try await until { gate.reached }
                c.scriptedEngineOpen = { _, _ in }
                try await f.session.openOfflineEpisode(ids[2], using: f.service, autoplay: false, enginePreference: .mpv)
                gate.resume()
            }
            await task.value
            #expect(remote == (action == "failure" ? [f.rows[1].url] : []))
            if action == "cancel" || action == "close" { #expect(opened.isEmpty) }
            else { #expect(!opened.isEmpty) }
            if action == "supersede" { #expect(c.originalSource?.url == f.rows[2].url) }
            if action == "success" { #expect(c.originalSource?.url == f.rows[1].url) }
            if action == "failure" {
                // Replay the provider's fallback with the SAME logical URL; the failed cache entry cannot win again.
                let fallback = c.library.databaseURL.deletingLastPathComponent().appendingPathComponent("晴空物语.wav") // l10n-ignore
                try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: [UInt8](repeating: 0, count: 32_000))).write(to: fallback)
                c.drives = LocalDrive(file: fallback)
                c.scriptedEngineOpen = { _, media in opened.append(media.url) }
                let url = try #require(remote.first)
                try await c.open(.init(source: .url(url), autoplay: false, enginePreference: .mpv))
                #expect(opened.last == fallback)
            }
        }
    }
}
