import Foundation
import Testing
@testable import Flayer

@MainActor
struct PlaybackItemStateTests {
    static func makeCoordinator(in folder: URL) -> PlaybackCoordinator {
        var config = PlaybackCoordinatorConfiguration(defaultEngine: .mpv, softwareRendering: true, audioEnabled: false,
                                                      persistHistory: false, playbackRangeStorageURL: nil)
        config.displayCapabilityOverride = .sdr
        config.similarFiles = .selected
        let coordinator = PlaybackCoordinator(configuration: config,
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("01 playlist.json"), preferences: nil, persistHistory: false),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("02 library.sqlite")),
            installsCommandRuntime: false)
        coordinator.transcriptCache = FlayerTranscriptCache(directory: folder.appendingPathComponent("03 transcripts"))
        coordinator.drives = DriveFixture()
        return coordinator
    }

    @Test func localOpenPublishesResolvingLoadingReadyAndClose() async throws {
        try await withCoordinator { c, folder in
            #expect(c.item.stage == .none)
            #expect(c.item.identity == nil)
            #expect(throws: TranscriptionInputError.noMedia) { try c.transcriptionInput() }
            var resolving: PlaybackItemState.Snapshot?
            c.onItemGenerationChanged = { [weak c] _ in
                guard let c, c.item.stage == .resolving else { return }
                resolving = c.item.snapshot
                #expect(throws: TranscriptionInputError.loading) { try c.transcriptionInput() }
            }
            let video = folder.appendingPathComponent("01 movie.mkv")
            try Data().write(to: video)
            let engine = ItemGate()
            defer { engine.release() }
            c.scriptedEngineOpen = { _, _ in await engine.suspend() }
            let open = Task { try await c.open(.init(source: .url(video), autoplay: false)) }
            await engine.entered()
            #expect(resolving?.stage == .resolving)
            #expect(resolving?.kind == nil)
            #expect(c.item.stage == .loading)
            #expect(c.item.kind == .localFile)
            #expect(c.item.title == video.lastPathComponent)
            #expect(c.item.identity == resolving?.identity)
            #expect(c.model.media == nil)
            #expect(try c.transcriptionInput().kind == .localFile)
            engine.release()
            try await open.value
            #expect(c.item.stage == .ready)
            #expect(c.item.identity == resolving?.identity)
            #expect(try c.transcriptionInput().playbackGeneration == resolving?.generation)
            c.close()
            #expect(c.item.stage == .none)
            #expect(c.item.identity == nil)
            #expect(throws: TranscriptionInputError.noMedia) { try c.transcriptionInput() }
        }
    }

    @Test func failedOpenPublishesFailureAndKeepsItsIdentity() async throws {
        try await withCoordinator { c, _ in
            let engine = ItemGate()
            defer { engine.release() }
            c.scriptedEngineOpen = { _, _ in
                await engine.suspend()
                throw FlayerError(category: .permissionDenied, message: "Scripted open failure")
            }
            let open = Task { try await c.open(.init(source: .url(Self.direct), autoplay: false)) }
            await engine.entered()
            let identity = c.item.identity
            #expect(c.item.stage == .loading)
            engine.release()
            await #expect(throws: FlayerError.self) { try await open.value }
            #expect(c.item.stage == .failed)
            #expect(identity != nil && c.item.identity == identity)
            #expect(throws: TranscriptionInputError.failed) { try c.transcriptionInput() }
        }
    }

    @Test func cancellingAnOpenPublishesNone() async throws {
        try await withCoordinator { c, _ in
            let engine = ItemGate()
            defer { engine.release() }
            c.scriptedEngineOpen = { _, _ in await engine.suspend() }
            let open = Task { try await c.open(.init(source: .url(Self.direct), autoplay: false)) }
            await engine.entered()
            let token = c.item.generation
            c.cancelOpen()
            engine.release()
            await #expect(throws: CancellationError.self) { try await open.value }
            #expect(c.item.generation == token &+ 1)
            #expect(c.item.stage == .none)
            #expect(c.item.identity == nil)
            #expect(throws: TranscriptionInputError.noMedia) { try c.transcriptionInput() }
        }
    }

    @Test(arguments: [false, true])
    func webPageRemainsResolvingUntilItsLiveStatusIsKnown(live: Bool) async throws {
        try await withCoordinator { c, _ in
            let resolver = ItemGate(), engine = ItemGate()
            defer { resolver.release(); engine.release() }
            let page = URL(string: "https://videos.example.com/watch/01")!
            let adapter = QualityFixtureAdapter(host: page.host!, status: live ? .live : .replay) {
                [.init(id: "01", variantID: "01", label: "720p", url: Self.direct, transport: .http, lineID: "local", height: 720)]
            }
            adapter.willFetch = { await resolver.suspend() }
            c.liveResolver = NativeLiveResolver(registry: .init(adapters: [adapter]), session: c.liveHTTPSession,
                                                selector: .init(probe: { _, _ in 200 }))
            c.scriptedEngineOpen = { _, _ in await engine.suspend() }
            let open = Task { try await c.open(.init(source: .url(page), autoplay: false)) }
            await resolver.entered()
            #expect(c.originalSource?.url == page)
            #expect(c.item.stage == .resolving)
            #expect(c.item.kind == nil)
            #expect(throws: TranscriptionInputError.loading) { try c.transcriptionInput() }
            resolver.release()
            await engine.entered()
            #expect(c.item.stage == .loading)
            #expect(c.item.kind == (live ? .live : .webPage))
            #expect(c.item.isLive == live)
            if live {
                #expect(throws: AudioExtractionError.live) { try c.transcriptionInput() }
            } else {
                #expect(try c.transcriptionInput().kind == .webVideo)
            }
            engine.release()
            try await open.value
            #expect(c.item.stage == .ready)
        }
    }

    @Test func recognitionCanStartWhileDriveDirectAndMediaServerItemsLoad() async throws {
        try await withCoordinator { c, _ in
            let server = URL(string: "https://server.example.com/stream")!
            c.registerVirtualSource(server, title: "Server movie")
            let cases: [(URL, PlaybackItemState.Kind, TranscriptionInput.Kind)] = [
                (DriveFixture.url, .driveFile, .driveFile), (Self.direct, .directURL, .directURL), (server, .mediaServer, .mediaServer)
            ]
            for (url, kind, input) in cases {
                let engine = ItemGate()
                defer { engine.release() }
                c.scriptedEngineOpen = { _, _ in await engine.suspend() }
                let open = Task { try await c.open(.init(source: .url(url), autoplay: false)) }
                await engine.entered()
                #expect(c.item.stage == .loading)
                #expect(c.item.kind == kind)
                #expect(c.model.media == nil)
                #expect(try c.transcriptionInput().kind == input)
                engine.release()
                try await open.value
            }
            c.adoptOpenedItemForTesting(.init(url: URL(string: "ftp://media.example.com/movie.mkv")!, kind: .url))
            #expect(throws: TranscriptionInputError.unsupported) { try c.transcriptionInput() }
        }
    }

    @Test func loadingAttachmentWaitsForTheScriptedEngine() async throws {
        try await withCoordinator { c, folder in
            let engine = ItemGate()
            defer { engine.release() }
            let (waiting, signal) = AsyncStream<Void>.makeStream()
            var trace: [String] = []
            let subtitle = folder.appendingPathComponent("04 transcript.srt")
            try Data().write(to: subtitle)
            c.scriptedEngineOpen = { _, _ in
                trace.append("load")
                await engine.suspend()
                trace.append("engine ready")
            }
            var waited = false
            c.willWaitToAttachTranscription = { waited = true; _ = signal.yield() }
            c.scriptedSubtitleAttach = { [weak c] url in
                #expect(c?.item.stage == .ready)
                #expect(url == subtitle)
                trace.append("attach")
                return true
            }
            let open = Task { try await c.open(.init(source: .url(Self.direct), autoplay: false)) }
            await engine.entered()
            let token = c.item.generation
            // The stream also ends when the attach call returns, so a missing wait fails the test instead of hanging it.
            let attach = Task { defer { signal.finish() }; return try await c.loadTranscriptionSubtitle(subtitle, for: token) }
            for await _ in waiting { break }
            #expect(waited, "The attachment must wait for the open instead of returning")
            #expect(trace == ["load"])
            engine.release()
            try await open.value
            #expect(try await attach.value)
            #expect(trace == ["load", "engine ready", "attach"])
        }
    }

    @Test func secondOpenSupersedesTheFirstAndItsWaitingAttachment() async throws {
        try await withCoordinator { c, folder in
            let engine = ItemGate()
            defer { engine.release() }
            let (waiting, signal) = AsyncStream<Void>.makeStream()
            let subtitle = folder.appendingPathComponent("04 transcript.srt")
            try Data().write(to: subtitle)
            c.scriptedEngineOpen = { _, media in
                if media.url == Self.direct { await engine.suspend() }
            }
            var waited = false
            c.willWaitToAttachTranscription = { waited = true; _ = signal.yield() }
            c.scriptedSubtitleAttach = { _ in Issue.record("A superseded result reached the engine"); return false }
            let first = Task { try await c.open(.init(source: .url(Self.direct), autoplay: false)) }
            await engine.entered()
            let token = c.item.generation
            // The stream also ends when the attach call returns, so a missing wait fails the test instead of hanging it.
            let attach = Task { defer { signal.finish() }; return try await c.loadTranscriptionSubtitle(subtitle, for: token) }
            for await _ in waiting { break }
            #expect(waited, "The attachment must wait for the open instead of returning")
            let second = URL(string: "https://media.example.com/second.mkv")!
            try await c.open(.init(source: .url(second), autoplay: false))
            engine.release()
            await #expect(throws: CancellationError.self) { try await first.value }
            await #expect(throws: CancellationError.self) { try await attach.value }
            #expect(c.item.identity == token &+ 1)
            #expect(c.item.stage == .ready)
            #expect(c.originalSource?.url == second)
        }
    }

    @Test func driveSubtitleExportReturnsExternalFileAndExplainsEmbeddedRefusal() async throws {
        try await withCoordinator { c, folder in
            c.scriptedEngineOpen = { _, _ in }
            try await c.open(.init(source: .url(DriveFixture.url), autoplay: false))
            let subtitle = folder.appendingPathComponent("04 sidecar.srt")
            try Data().write(to: subtitle)
            c.updateExternalSubtitlePaths(from: [Self.externalTrack(subtitle)])
            #expect(try await c.exportSubtitleTrack(.init(kind: .subtitle, raw: "1")) == subtitle)
            do {
                _ = try await c.exportSubtitleTrack(.init(kind: .subtitle, raw: "2"))
                Issue.record("Expected an embedded subtitle refusal")
            } catch let error as FlayerError {
                #expect(error.category == .unsupportedFormat)
                #expect(error.message == SubtitleActionAvailability.remoteEmbeddedTrackReason)
            }
        }
    }

    @Test func openingClearsPreviousPlaybackMeasurementsAndStagedSubtitles() async throws {
        try await withCoordinator { c, folder in
            c.scriptedEngineOpen = { _, _ in }
            try await c.open(.init(source: .url(Self.direct), autoplay: false))
            c.model.subtitleDelay = 1.5
            c.model.audioDelay = -0.5
            c.model.currentChapterIndex = 3
            c.hdrPresentation.output = .mpvEDR
            c.hdrPresentation.reason = "Previous HDR output"
            let subtitle = folder.appendingPathComponent("04 old.srt")
            c.updateExternalSubtitlePaths(from: [Self.externalTrack(subtitle)])
            var files: TranscriptionScratchFiles? = TranscriptionScratchFiles(parent: folder)
            weak var previousFiles = files
            c.retainTranscriptionFiles(try #require(files))
            files = nil
            let session = FlayerSession(controller: c)
            let oldLoad = session.beginDanmakuLoad()
            let reset = c.onItemGenerationChanged
            // Observe the state before the engine can publish anything for the new generation.
            c.onItemGenerationChanged = { [weak c] _ in
                reset?(false)
                guard let c, c.item.stage == .resolving else { return }
                #expect(c.model.subtitleDelay == 0)
                #expect(c.model.audioDelay == 0)
                #expect(c.model.currentChapterIndex == nil)
                #expect(c.hdrPresentation.output == .sdr && c.hdrPresentation.reason == nil)
                #expect(c.aiSubtitleFile(for: .init(kind: .subtitle, raw: "1")) == nil)
            }
            session.ui.vodDanmaku = .init(title: "Previous comments", items: [], mediaURL: Self.direct)
            session.ui.manualSubtitle = "Previous subtitle"
            try await c.open(.init(source: .url(Self.other), autoplay: false))
            #expect(session.ui.vodDanmaku == nil)
            #expect(session.ui.manualSubtitle == nil)
            c.model.media = .init(title: "Reopened movie", sourceURL: Self.direct, engine: .mpv, renderer: "fixture")
            #expect(!session.applyDanmaku([], title: "Previous comments", for: Self.direct, load: oldLoad))
            #expect(previousFiles == nil)
        }
    }

    @Test func engineSwitchAfterAFailedOpenReopensTheSameSource() async throws {
        try await withCoordinator { c, _ in
            var opens: [FlayerEngineKind] = []
            c.scriptedEngineOpen = { engine, _ in
                opens.append(engine)
                if engine == .avfoundation {
                    throw FlayerError(category: .unsupportedFormat, message: "Refused", recoveries: [.switchEngine(.mpv)])
                }
            }
            await #expect(throws: (any Error).self) {
                try await c.open(.init(source: .url(Self.direct), autoplay: false, enginePreference: .avfoundation))
            }
            #expect(c.item.stage == .failed)
            try await c.switchEngine(.mpv)
            #expect(opens == [.avfoundation, .mpv], "The recovery reopens the file instead of only changing the default engine")
            #expect(c.item.stage == .ready)
            #expect(c.originalSource?.url == Self.direct)
        }
    }

    @Test func reopeningTheSameFileKeepsItsCommentsAndTranscriptFilesButAnotherFileDropsThem() async throws {
        try await withCoordinator { c, folder in
            c.scriptedEngineOpen = { _, _ in }
            let session = FlayerSession(controller: c)
            try await c.open(.init(source: .url(Self.direct), autoplay: false))
            var files: TranscriptionScratchFiles? = TranscriptionScratchFiles(parent: folder)
            weak var scratch = files
            c.retainTranscriptionFiles(try #require(files))
            files = nil
            session.ui.vodDanmaku = .init(title: "Comments", items: [], mediaURL: Self.direct)
            session.ui.manualSubtitle = "Typed subtitle"
            let load = session.beginDanmakuLoad()
            // Repeat one, an engine switch and a retry all reopen the same file.
            try await c.open(.init(source: .url(Self.direct), autoplay: false, enginePreference: .avfoundation))
            #expect(session.ui.vodDanmaku != nil)
            #expect(session.ui.manualSubtitle == "Typed subtitle")
            #expect(scratch != nil, "With history off the scratch transcript is the only copy")
            c.model.media = .init(title: "Movie", sourceURL: Self.direct, engine: .mpv, renderer: "fixture")
            #expect(session.applyDanmaku([], title: "Comments", for: Self.direct, load: load), "A load started before the reopen still lands")
            try await c.open(.init(source: .url(Self.other), autoplay: false))
            #expect(session.ui.vodDanmaku == nil)
            #expect(session.ui.manualSubtitle == nil)
            #expect(scratch == nil)
        }
    }

    @Test func recognitionRecapturesIdentityAndCachesASupersededResult() async throws {
        try await withCoordinator { c, folder in
            let versions = VersionSequence()
            c.drives = DriveFixture(readVersion: { await versions.next() })
            c.configuration.persistHistory = true
            var source = MediaSource(url: DriveFixture.url, kind: .url)
            source.driveID = "fixture"
            c.adoptOpenedItemForTesting(source)
            let input = try c.transcriptionInput()
            let gate = ItemGate()
            defer { gate.release() }
            let options = TranscriptionPipelineOptions(spokenLanguage: "en")
            let job = PlaybackTranscriptionJob(coordinator: c, input: input, speech: FixtureSpeech(gate: gate),
                                               engine: .whisper, options: options, scratchParent: folder,
                                               scriptedExtraction: { _, output in try Data().write(to: output) })
            c.scriptedSubtitleAttach = { _ in Issue.record("An obsolete transcript was attached"); return false }
            let run = job.start(options: options)
            await gate.entered()
            #expect(await versions.count == 2)
            c.close()
            gate.release()
            await run.value
            #expect(job.pipeline.state.outcome == .finished)
            #expect(!job.pipeline.state.transcriptLoaded)
            let identity = try #require(TranscriptIdentity.drive(source.url, version: .init(size: 4096)))
            #expect(await c.transcriptCache.lookup(identity)?.manifest.lineCount == 1)
        }
    }

    private func withCoordinator(_ body: @MainActor (PlaybackCoordinator, URL) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("item-state")
        let c = Self.makeCoordinator(in: folder)
        defer { c.library.close(); try? FileManager.default.removeItem(at: folder) }
        do { try await body(c, folder) }
        catch { await c.shutdown(); throw error }
        await c.shutdown()
    }

    private nonisolated static let direct = URL(string: "https://media.example.com/movie.mkv")!
    private nonisolated static let other = URL(string: "https://media.example.com/other.mkv")!

    private static func externalTrack(_ url: URL) -> MPVTrack {
        .init(id: 1, kind: "sub", title: "", language: "en", codec: "subrip", selected: true, external: true,
              isDefault: false, forced: false, ffIndex: nil, externalFilename: url.path, width: nil, height: nil, channels: nil)
    }
}

private struct DriveFixture: RemoteDriveResolving {
    static let url = URL(string: "https://drive.example.com/movie.mkv")!
    var readVersion: @Sendable () async -> RemoteDriveVersion? = { nil }
    func owns(_ url: URL) -> Bool { url == Self.url }
    func driveID(of url: URL) -> String? { owns(url) ? "fixture" : nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    func version(of source: MediaSource) async throws -> RemoteDriveVersion? { await readVersion() }
}

private actor VersionSequence {
    private(set) var count = 0

    func next() -> RemoteDriveVersion? {
        count += 1
        return count == 1 ? nil : .init(size: 4096)
    }
}

private final class FixtureSpeech: AITranscriber {
    let identifier = "fixture", displayName = "Fixture"
    let isAvailable = true
    private let gate: ItemGate

    init(gate: ItemGate) { self.gate = gate }

    func transcribe(mediaURL: URL, language: String, progress: ((Double) -> Void)?) async throws -> [SubtitleCue] {
        await gate.suspend()
        return [.init(start: 0, end: 1, text: "Hello")]
    }

    func cancel() {}
}

@MainActor
private final class ItemGate {
    private let arrival = AsyncStream<Void>.makeStream()
    private let exit = AsyncStream<Void>.makeStream()

    func suspend() async {
        arrival.continuation.yield()
        for await _ in exit.stream { break }
    }

    func entered() async {
        for await _ in arrival.stream { break }
    }

    func release() { exit.continuation.yield(); exit.continuation.finish() }
}
