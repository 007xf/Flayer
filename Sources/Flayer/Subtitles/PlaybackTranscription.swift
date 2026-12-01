import Foundation

@MainActor
extension PlaybackCoordinator {
    func cachedTranscript(for input: TranscriptionInput, variant: TranscriptVariant) async -> CachedTranscript? {
        let cache = transcriptCache
        guard configuration.persistHistory, await cache.hasIndex(), let identity = await transcriptionIdentity(for: input),
              configuration.persistHistory else { return nil }
        let result = await cache.lookup(identity, variant: variant)
        return configuration.persistHistory && generation == input.playbackGeneration ? result : nil
    }

    func automaticTranscript(for input: TranscriptionInput, history: Bool, preference: Bool) async -> CachedTranscript? {
        let cache = transcriptCache
        guard history, preference, await cache.hasIndex(), let identity = await transcriptionIdentity(for: input) else { return nil }
        let entry = await cache.lookup(identity)
        return FlayerTranscriptCache.shouldAutoReuse(history: history, preference: preference, hasEntry: entry != nil) ? entry : nil
    }

    func useCachedTranscript(_ entry: CachedTranscript, for input: TranscriptionInput) async throws -> Bool {
        guard configuration.persistHistory else { throw CancellationError() }
        return try await loadTranscriptionSubtitle(entry.subtitle, for: input.playbackGeneration)
    }
}

extension TranscriptIdentity {
    static func resolve(for source: MediaSource, kind: TranscriptionInput.Kind, page: URL, drives: any RemoteDriveResolving,
                        headers: [String: String], engineSize: @Sendable () async -> Int64?) async -> Self? {
        switch kind {
        case .localFile: return local(source.url)
        case .webVideo: return web(page)
        case .driveFile:
            if let version = try? await drives.version(of: source), let identity = drive(source.url, version: version) {
                return identity
            }
            guard let size = await engineSize(), size > 0 else { return nil }
            return drive(source.url, version: .init(size: size))
        case .directURL, .mediaServer:
            let length: Int64?
            if let size = await engineSize(), size > 0 { length = size }
            else { length = await TranscriptionHTTPMetadata.size(of: source.url, headers: headers) }
            return length.flatMap { direct(source.url, size: $0, mediaServer: kind == .mediaServer) }
        }
    }
}

enum TranscriptionHTTPMetadata {
    /// A direct stream may report no size through the playback engine. Ask its original HTTP origin for headers only.
    static func size(of url: URL, headers: [String: String]) async -> Int64? {
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: 15)
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if url.scheme?.lowercased() == "http" { configuration.connectionProxyDictionary = [:] }
        else { WebDAVClient.applyProxy(WebDAVClient.proxyURL, to: configuration, for: request) }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(for: request, delegate: NoRedirect()),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

/// Holds SRTs used by the current playback and the translation retry. WAVs are scoped to the speech call.
final class TranscriptionScratchFiles: Sendable {
    let folder: URL

    init(parent: URL = FileManager.default.temporaryDirectory) {
        folder = parent.appendingPathComponent("Flayer-Transcription-" + UUID().uuidString, isDirectory: true)
    }

    func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func discard() { try? FileManager.default.removeItem(at: folder) }
    deinit { discard() }
}

private struct PlaybackSpeechEngine: @unchecked Sendable {
    let engine: AITranscriber
}

/// A panel owns one job at a time. All artifacts are staged until the job finishes, so a cancel cannot publish them.
@MainActor
final class PlaybackTranscriptionJob {
    let pipeline: TranscriptionPipeline
    private let input: TranscriptionInput
    private weak var coordinator: PlaybackCoordinator?
    private let speech: PlaybackSpeechEngine
    private let engine: TranscriptVariant.Engine
    private let model: URL?
    private let files: TranscriptionScratchFiles
    /// Tests can supply an extraction that never launches ffmpeg or contacts a remote origin.
    private let scriptedExtraction: (@Sendable (MediaSource, URL) async throws -> Void)?
    private let cacheGeneration: UUID
    private let historyAtStart: Bool
    private var ownerGeneration: UInt64
    private var transcriptAttached = false
    private var recognitionOptions: TranscriptionPipelineOptions
    private var started: Task<Void, Never>?
    private var identity: TranscriptIdentity?
    private var preservingStagingForDeletion = false

    init(coordinator: PlaybackCoordinator, input: TranscriptionInput, speech: AITranscriber, engine: TranscriptVariant.Engine,
         model: URL? = nil, options: TranscriptionPipelineOptions, scratchParent: URL = FileManager.default.temporaryDirectory,
         scriptedExtraction: (@Sendable (MediaSource, URL) async throws -> Void)? = nil) {
        self.coordinator = coordinator
        self.input = input
        self.speech = PlaybackSpeechEngine(engine: speech)
        self.engine = engine
        self.model = model
        self.scriptedExtraction = scriptedExtraction
        files = TranscriptionScratchFiles(parent: scratchParent)
        cacheGeneration = coordinator.transcriptCache.generation
        historyAtStart = coordinator.configuration.persistHistory
        ownerGeneration = input.playbackGeneration
        recognitionOptions = options
        pipeline = TranscriptionPipeline(options: Self.withExtraction(options, engine: engine))
        coordinator.transcriptCache.registerWriter(in: files.folder, job: self)
    }

    @discardableResult
    func start(options: TranscriptionPipelineOptions) -> Task<Void, Never> {
        if let started { return started }
        recognitionOptions = options
        let options = Self.withExtraction(options, engine: engine)
        let run = pipeline.start(options: options, dependencies: dependencies(options: options))
        started = run
        return run
    }

    @discardableResult
    func retryTranslation(options: TranscriptionPipelineOptions) -> Task<Void, Never>? {
        var options = Self.withExtraction(options, engine: engine)
        let recognitionLanguage = recognitionOptions.spokenLanguage
        if !AppleSpeechTranscriber.requiresLanguage(recognitionLanguage) || pipeline.state.detectedLanguage != nil {
            options.spokenLanguage = recognitionLanguage
        }
        return pipeline.startTranslationOnly(options: options, dependencies: dependencies(options: options))
    }

    func cancel() { pipeline.cancel() }

    func cancelForDeletion() async {
        preservingStagingForDeletion = true
        await pipeline.cancelAndWait()
        preservingStagingForDeletion = false
    }

    func forgetDeletedResults(_ urls: Set<URL>) { pipeline.forgetDeletedResults(urls) }

    private static func withExtraction(_ options: TranscriptionPipelineOptions, engine: TranscriptVariant.Engine) -> TranscriptionPipelineOptions {
        var options = options
        options.separatesAudioExtraction = true
        options.speechEngine = engine
        return options
    }

    nonisolated static func permitsPersistentTranslationCache(historyAtStart: Bool, historyNow: Bool) -> Bool {
        historyAtStart && historyNow
    }

    private func dependencies(options: TranscriptionPipelineOptions) -> TranscriptionPipelineDependencies {
        let speech = self.speech, files = self.files, input = self.input
        let scriptedExtraction = self.scriptedExtraction
        let language = recognitionOptions.spokenLanguage
        let quality = engine == .whisper ? recognitionOptions.quality : nil
        return TranscriptionPipelineDependencies(
            transcribe: { [weak self] progress in
                guard let self, let coordinator = await self.coordinator else { throw CancellationError() }
                await self.captureIdentity()
                try Task.checkCancellation()
                var refresh: (@Sendable () async throws -> MediaSource)?
                if input.kind == .webVideo || input.kind == .driveFile {
                    refresh = { try await coordinator.transcriptionSource(for: input, refreshingExpiredAddress: true) }
                }
                let authorize: (@Sendable (MediaSource) throws -> MediaSource)?
                if input.kind == .driveFile {
                    authorize = try await coordinator.transcriptionAuthorizer(for: input)
                } else {
                    authorize = nil
                }
                let playable: MediaSource
                do { playable = try await coordinator.transcriptionSource(for: input) }
                catch AudioExtractionError.expired {
                    guard let refreshAddress = refresh else { throw AudioExtractionError.expired }
                    playable = try await refreshAddress()
                    refresh = nil
                }
                let duration = await coordinator.model.duration
                try Task.checkCancellation()
                try files.prepare()
                let wav = files.folder.appendingPathComponent("audio.wav")
                var succeeded = false
                defer {
                    try? FileManager.default.removeItem(at: wav)
                    if !succeeded { files.discard() }
                }
                if let scriptedExtraction {
                    try await scriptedExtraction(playable, wav)
                } else {
                    let cacheRoute = await coordinator.transcriptionCacheRoute(for: playable, expectedGeneration: input.playbackGeneration)
                    let bodyFailure = await coordinator.transcriptionDriveBodyFailure(for: input)
                    let confirmProxy = await coordinator.transcriptionConfirmProxy()
                    try await AudioExtractor().extract(from: playable, to: wav, duration: duration, quality: quality,
                        refresh: refresh, authorize: authorize, cacheRoute: cacheRoute, driveBodyFailure: bodyFailure,
                        confirmProxy: confirmProxy,
                        detailProgress: { progress.audio($0, $1) })
                }
                await self.captureIdentity()
                try Task.checkCancellation()
                progress(TranscriptionPipelineState.extractionShare)
                let cues = try await speech.engine.transcribe(audioURL: wav, language: language) {
                    progress(TranscriptionPipelineState.extractionShare + $0 * (1 - TranscriptionPipelineState.extractionShare))
                }
                try Task.checkCancellation()
                succeeded = !cues.isEmpty
                let whisper = speech.engine as? WhisperCLITranscriber
                return TranscriptionOutput(cues: cues, detectedLanguage: whisper?.lastDetectedLanguage, note: whisper?.lastNote,
                                           whisperSummary: whisper?.lastRunSummary)
            },
            cancelTranscription: { speech.engine.cancel() },
            writeTranscript: { [weak self] cues in
                guard let self else { throw CancellationError() }
                let url = files.folder.appendingPathComponent("transcript.srt")
                let subtitles = SubtitleController()
                subtitles.replaceCues(cues, format: .srt)
                try subtitles.save(to: url)
                do {
                    let spoken = AIResultRecord.recognizedLanguage(self.recognitionOptions.spokenLanguage) ?? self.pipeline.state.detectedLanguage
                    let record = AIResultRecord.transcript(language: spoken, engine: self.engine, modelName: AIResultRecord.whisperModelName(self.model),
                                                           identity: self.identity, now: Date())
                    try AIResultSidecar.write(record, nextTo: url)
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
                return url
            },
            loadTranscript: { [weak self] url, _ in
                guard let self, let coordinator = self.coordinator else { throw CancellationError() }
                if self.ownerGeneration == coordinator.generation {
                    coordinator.retainTranscriptionFiles(files)
                    do {
                        self.transcriptAttached = try await coordinator.loadTranscriptionSubtitle(url, for: self.ownerGeneration)
                        // The system engine may reopen this item in mpv with the subtitle attached.
                        self.ownerGeneration = coordinator.generation
                        coordinator.retainTranscriptionFiles(files)
                        return
                    } catch is CancellationError where self.ownerGeneration != coordinator.generation && !Task.isCancelled {
                        // A newer open won the race. The recognition can still be saved below.
                    }
                }
                try Task.checkCancellation()
                self.transcriptAttached = false
                // Translation requires the owning item. Save the recognition variant before that step cancels.
                if options.translates {
                    var recognition = options
                    recognition.translates = false
                    try self.publish(self.pipeline.state, options: recognition, translatedCount: nil)
                }
            },
            translate: { [weak self] request, progress in
                guard let self, let coordinator = self.coordinator, self.ownerGeneration == coordinator.generation else {
                    throw CancellationError()
                }
                let generation = self.ownerGeneration
                // The persistent translation cache is switched off only while history is off.
                let history = Self.permitsPersistentTranslationCache(historyAtStart: self.historyAtStart, historyNow: coordinator.configuration.persistHistory)
                return try await TranscriptionPipelineTranslation.run(request, progress: progress,
                    using: coordinator.translationService, persistHistory: history, recordStagedOutput: { url in
                        _ = try coordinator.transcriptCache.recordTranslation(at: url, source: request.source, language: request.targetLanguage,
                                                                              engine: request.engine, stagingFolder: files.folder)
                    }, stagedOutputLoader: { url in
                        _ = try await coordinator.loadTranscriptionSubtitle(url, for: generation)
                    })
            },
            publish: { [weak self] state, options, translatedCount in
                guard let self else { throw CancellationError() }
                try self.publish(state, options: options, translatedCount: translatedCount)
            },
            discardStaging: { [weak self] in
                guard self?.preservingStagingForDeletion != true else { return }
                if let coordinator = self?.coordinator { coordinator.discardTranscriptionFiles(files) }
                else { files.discard() }
            },
            transcriptIsAttached: { [weak self] in self?.transcriptAttached ?? false }
        )
    }

    private func captureIdentity() async {
        guard identity == nil, historyAtStart, let coordinator, coordinator.configuration.persistHistory,
              cacheGeneration == coordinator.transcriptCache.generation else { return }
        identity = await coordinator.transcriptionIdentity(for: input)
    }

    private func publish(_ state: TranscriptionPipelineState, options: TranscriptionPipelineOptions, translatedCount: Int?) throws {
        guard let coordinator else { throw CancellationError() }
        let cache = coordinator.transcriptCache
        guard historyAtStart, coordinator.configuration.persistHistory, cacheGeneration == cache.generation,
              let identity, let url = state.transcriptFile else { return }
        // Skip indexing when an engine accepted the VAD options but its effective mode is unknown.
        if let summary = state.whisperSummary, summary.vadRequested && !summary.vadRan && !summary.vadRetriedWithoutModel { return }
        var variantOptions = recognitionOptions
        variantOptions.translates = options.translates
        variantOptions.targetLanguage = options.targetLanguage
        variantOptions.mode = options.mode
        variantOptions.engine = options.engine
        let variant = TranscriptVariant(engine: engine, model: model, options: variantOptions,
                                        vadEnabled: state.whisperSummary?.vadRan ?? false)
        try cache.publish(identity: identity, variant: variant, transcript: url, translation: state.translatedFile, lineCount: state.lineCount,
                          detectedLanguage: state.detectedLanguage, translatedLineCount: translatedCount, generation: cacheGeneration)
    }
}
